---
title: "The Real-Time Audio Callback: Deadline Budgets, Lock-Free Handoff, and the Discipline of Never Blocking"
description: "How audio software meets hard deadlines on general-purpose operating systems: the arithmetic of buffer sizing, the contract the real-time callback must obey, and the kernel behaviors that break it."
date: "2026-11-25"
author: "Leonardo Benicio"
tags: ["real-time systems","audio","lock-free","scheduling","latency","systems design"]
categories: ["Systems Design","Real-Time Systems"]
draft: false
cover: "https://cdn.lbenicio.dev/static/images/blog/the-real-time-audio-callback-deadline-budgets-lock-free-handoff-and-the-discipline-of-never-blocking-2026-11-25.jpg"
coverAlt: "Abstract technical illustration of a circular audio buffer as a segmented ring of glowing blocks with a sweeping read pointer, over a faint lattice of processor cores and a weaving waveform thread."
---

Audio is the most demanding workload that most general-purpose operating systems ever run, and it is demanding in an unusual way. It does not need much throughput. A 64-channel, 96 kHz, 32-bit floating-point stream is roughly 24 MB/s, which a modern memory bus moves without noticing. What audio needs is *bounded* latency: every buffer must be delivered before a hardware deadline that never moves, and a missed deadline is not a slowdown but an audible defect.

That combination — modest throughput, hard deadline — is what makes audio a systems problem rather than a DSP problem. The algorithms are well understood and mostly settled. The difficulty is arranging for a general-purpose kernel, a shared CPU, a paged address space, and a handful of unrelated threads to conspire to run one function on time, every time, for hours at a stretch.

This article is about that arrangement. It covers the arithmetic of the deadline, the contract the audio callback must obey, the ways a normal operating system violates the assumptions that contract depends on, and the patterns — preallocation, lock-free handoff, priority discipline — that make the whole thing work in practice.

## The Deadline Budget

Start with arithmetic, because most design decisions in an audio engine fall out of it.

Digital audio is a stream of frames at a fixed rate, commonly 44,100, 48,000, or 96,000 frames per second. The hardware consumes them continuously. Software, however, works in blocks. The device's DMA engine reads from a circular buffer of `P × N` frames, where `N` is the period size and `P` is the number of periods. When the engine has consumed a period, it raises an interrupt, and the driver asks the application to refill the region that has just been freed.

The time available to produce one period is:

```
T_period = N / f_s
```

At 48 kHz with `N = 128`, that is 2.67 ms. With `N = 256`, 5.33 ms. With `N = 1024`, 21.3 ms. That number is the entire budget: wake up, run the graph, write the samples, return.

Output latency is a different quantity. It is the whole buffer divided by the sample rate, plus the converter's own delay and any analog reconstruction filtering:

```
L_out = (P × N) / f_s + L_dac
```

With `P = 2` and `N = 128` at 48 kHz, the software-side latency is about 5.33 ms; with `P = 3`, about 8 ms.

The period count is slack, and it is worth being precise about what it buys. With two periods, the application must fill one period while the hardware consumes the other. It has exactly `T_period` to do so, and if it is late, the DMA engine reaches stale or uninitialized data immediately. With three periods, one late wakeup can be absorbed: the application falls a period behind but the engine still has valid data. With four, two late wakeups. The cost is linear in latency; the benefit is linear in tolerance for scheduling jitter.

This is the central trade-off of the field. Smaller `N` reduces latency and increases the *relative* cost of everything else: per-block fixed overhead, wakeup jitter, cache warm-up, and the probability that some unrelated kernel activity lands inside the window. A 64-frame period at 48 kHz is 1.33 ms. In 1.33 ms, a single minor page fault is survivable and a major one is not. A lock acquisition that blocks behind a lower-priority thread is not. A scheduler that decides to run a background indexing job on the same core is not.

Round-trip latency — the figure that matters for live monitoring, where a performer hears their own processed signal — is the sum of input latency, processing time, and output latency, plus the converters on both ends. Because every term is additive and the software terms are directly controlled by buffer sizing, the pressure to use small buffers originates in the monitoring use case and propagates backward into every other design decision.

There is a second-order effect that is easy to miss: the *variance* of the callback's execution time matters as much as its mean. A graph that takes 0.8 ms on average but occasionally takes 4 ms is worse than one that takes 1.5 ms consistently, because the buffer must be sized for the tail. Audio engineers care about worst-case execution time in a way that throughput-oriented engineers usually do not.

## The Callback Contract

The audio callback — `process()` in JACK, the render callback in CoreAudio's HAL, the buffer-fill loop around `IAudioRenderClient` in WASAPI, `snd_pcm_writei` in a plain ALSA program — has an unusual contract. It must complete within a deadline, and it must not perform any operation whose duration is unbounded or dependent on the progress of another thread.

The standard list of forbidden operations:

**Allocation and deallocation.** `malloc`, `new`, a `std::vector` that grows, `std::string` construction, `std::function` built from a capturing lambda, copying a `std::shared_ptr` (atomic refcount), `std::async`. Allocators take locks, may call `mmap` or extend the heap, and can trigger page faults. A `malloc` that finds a free chunk in a fast bin costs nanoseconds; one that has to ask the kernel for memory costs microseconds to milliseconds. The distribution is what kills you, not the mean.

**Locks that a non-real-time thread can hold.** A `std::mutex` shared with the UI thread is a priority-inversion hazard. If the UI thread holds it and is preempted — which it will be, because it runs at normal priority on a machine with other work — the audio thread blocks until the UI thread is scheduled again. On a loaded desktop that can be tens of milliseconds.

**Unbounded loops.** Iterating a list whose length is controlled by a network peer, draining a queue that "usually" holds a few elements, walking a plugin chain whose depth is set at runtime.

**System calls.** `read`, `write`, `open`, `fstat`, `printf`, `syslog`. Syscalls can block, can fault, and can be preempted mid-execution. Some are cheap enough in practice — `clock_gettime` for `CLOCK_MONOTONIC` is served by the vDSO and does not enter the kernel at all — but the safe default is to treat the syscall boundary as forbidden.

**I/O of any kind, including logging.** Logging is the most common accidental violation. A `printf` on an error path that "never fires" will fire at the worst possible moment, and formatting plus writing to a terminal is measured in milliseconds.

**Exceptions and unwinding.** Throwing is not inherently hostile to real-time code on most ABIs, but the unwinder may allocate and its cost is not bounded in any way you can rely on. Catch at the boundary; do not throw inside.

**Waiting on anything.** Condition variables, futures, `join`, GPU fences, disk reads.

What remains is a surprisingly large space: arithmetic, SIMD intrinsics, virtual calls (dispatch is a load and an indirect branch; it does not allocate), stack allocation, reads and writes into preallocated buffers, atomics with bounded retry, and reads from lock-free queues whose producers have already published.

The mental model that makes this tractable: **the callback consumes a plan that was prepared elsewhere.** The UI thread decides which plugins are loaded, how parameters are set, what the routing graph looks like. The callback executes that plan on the current block of samples. Any decision requiring allocation, I/O, or coordination with a non-real-time thread must be made before the callback runs and communicated to it through a preallocated, lock-free channel.

This is why a mature audio engine looks like a small operating system: a graph of nodes, a topological scheduler, a message queue for parameter changes, a pool of preallocated buffers sized to the largest block the device might request, and a strict separation between the control plane and the data plane.

## Why the General-Purpose OS Is Not on Your Side

The contract above assumes that the audio thread, once runnable, will be scheduled promptly and will not be interrupted by anything it did not ask for. A default Linux, Windows, or macOS configuration guarantees neither.

Four mechanisms account for most missed deadlines.

**Scheduler latency.** The audio thread becomes runnable when the driver's interrupt handler signals it. Between that moment and the first instruction of the callback, the kernel must run the interrupt handler (or the threaded IRQ), wake the waiting task, choose a CPU, and perform a context switch. Each step is short, but none of them is bounded by anything the application controls, and all of them are affected by what else the CPU is doing. A core running a tight compute loop at normal priority will not be preempted instantly.

**Page faults.** The first touch of any buffer costs a page fault. So does any access to a page the kernel has reclaimed. A fault on the audio thread is not merely slow: it may require I/O, and it will certainly take the thread off the CPU. The standard mitigation is to touch every buffer at startup and then lock it into memory.

**Priority inversion.** Named above, but worth treating as a distinct failure mode. The problem is not that the audio thread is slow; it is that the audio thread is *waiting* for a thread that has no deadline at all, and the wait is unbounded.

**Power management and frequency scaling.** A core that has been idle enters a deep C-state, and waking from it takes time. A CPU running at a low P-state takes longer to execute the same DSP graph. Both effects are invisible in a benchmark that runs the callback in a tight loop and very visible in an application that runs it once every 2.67 ms.

None of these are exotic. They are the normal behavior of a general-purpose system, and they are precisely why the audio callback must be written as if it were running on a machine with no spare capacity, no cooperative scheduler, and no second chances. The next sections look at the three disciplines that make that assumption survivable: getting the thread the priority it needs, getting memory into a state where touching it cannot fault, and moving data between the real-time thread and the rest of the program without ever blocking it.

## Priority Discipline: Making the Scheduler an Ally

A real-time thread is not merely a thread with a high priority value. It is a thread that has been given a scheduling policy which the kernel interprets as a promise: when this thread becomes runnable, it should run before ordinary work, and it should not be preempted by anything less urgent. On Linux, that means `SCHED_FIFO` or `SCHED_RR` with a priority in the range 1–99. On Windows, it means the Multimedia Class Scheduler Service (MMCSS) with the `Pro Audio` task, or the AVRT API (`AvSetMmThreadCharacteristics`). On macOS, it means a thread policy with `THREAD_TIME_CONSTRAINT_POLICY`, or the newer audio workgroup APIs that coordinate with the kernel's real-time scheduler.

The details differ, but the shape is the same: the audio thread must be distinguishable from the hundreds of other threads that want CPU time, and the kernel must be willing to run it immediately when the device interrupt arrives.

On Linux, a process needs either `CAP_SYS_NICE` or a nonzero `RLIMIT_RTPRIO` to use real-time policies. The common arrangement is a udev rule or a PAM module that grants the audio group the right to set `SCHED_FIFO` up to a modest priority, often 70 or 80. The exact number matters less than the relationship: the audio thread should outrank the UI, the network stack, and any background indexing, but it should not outrank the kernel's own critical threads. Priorities 1–99 are reserved for real-time tasks; the kernel's `migration` and `watchdog` threads typically run at 99 or close to it. Putting the audio thread at 80 leaves room for the kernel to do its housekeeping.

There is a trap here that catches almost everyone once. Linux's real-time scheduler has a bandwidth cap, controlled by `/proc/sys/kernel/sched_rt_runtime_us` and `sched_rt_period_us`. By default, real-time tasks may consume at most 95% of each period; the remaining 5% is reserved for non-real-time work. If the audio thread tries to run longer than that, the kernel throttles it — it stops the thread until the next period. A DSP graph that occasionally exceeds 95% CPU will not simply run slowly; it will be forcibly descheduled, and the result is a burst of xruns. The fix is either to reduce the load or to raise the runtime limit, but the limit exists for a reason: without it, a runaway real-time thread can lock up the machine. Treat the 95% ceiling as a hard budget, not a suggestion.

CPU affinity is the next lever. The audio thread should be pinned to a core, and that core should be isolated from the general scheduler. On Linux, `isolcpus` or `cpuset` can remove a core from the load balancer; the audio thread and the device interrupt can then be placed on it. The interrupt handler for the audio interface should be steered to the same core, or to a core that shares a cache with it, so that the wakeup does not cross a socket. On a multi-socket machine, crossing a socket costs hundreds of nanoseconds and can cost much more if the memory controller is busy. `taskset`, `numactl`, and writing to `/proc/irq/*/smp_affinity` are the tools.

Priority inheritance is sometimes offered as a solution to priority inversion, and it is worth understanding why it is not a solution here. A priority-inheriting mutex (`PTHREAD_PRIO_INHERIT`) will temporarily raise the priority of a low-priority thread that holds a lock the audio thread wants. That prevents the worst case, but it does not make the wait bounded: the low-priority thread still has to be scheduled, still has to finish its critical section, and may still be preempted by interrupts or higher-priority work. The audio thread is still waiting on a thread that has no deadline. The only robust answer is to avoid sharing mutable state through locks in the first place.

Measurement is part of the discipline. `cyclictest` from `rt-tests` measures the latency between a timer expiry and the wakeup of a real-time thread; running it for hours on the target machine will reveal whether the system can meet a 1 ms deadline. `ftrace` and `perf sched` can show where the time goes when it cannot. The audio engine itself should count xruns and callback-duration overruns, and expose them through a non-real-time path. A system that has never been measured is a system that has never been tested.

## Memory That Cannot Fault

The audio callback must not fault. A page fault on the audio thread is not a performance problem; it is a deadline violation. The fault handler may need to allocate a page, zero it, read it from swap, or wait for a disk. Even a minor fault, which maps a page that is already in memory, takes microseconds and involves the kernel. A major fault can take milliseconds. Neither belongs in a 2.67 ms budget.

The first line of defense is to preallocate everything the callback will ever touch, at the maximum size it will ever need. If the device can request blocks up to 2048 frames, allocate buffers for 2048 frames, not for the current block size. If the graph can have 64 channels, allocate 64 channel pointers and 64 buffers, even if the session currently uses two. Growth is the enemy: a `std::vector` that resizes inside the callback is a disaster waiting for a busy day.

The second line is to lock those allocations into physical memory. On Linux, `mlockall(MCL_CURRENT | MCL_FUTURE)` prevents the kernel from paging out the process's memory and from overcommitting future allocations. It requires a sufficient `RLIMIT_MEMLOCK`, which is often set low by default; a real-time audio process typically needs to raise it or run with `CAP_IPC_LOCK`. On Windows, `VirtualLock` does the same for a range; on macOS, `mlock` is available but the system may still page out memory under pressure. Locking is not a substitute for preallocation, but it removes one class of unpredictable delay.

The third line is to touch every page before the callback runs. `mlockall` locks pages that are already mapped, but the first write to a freshly allocated page still causes a fault to establish the mapping. The standard trick is to write a zero to every cache line of every buffer during initialization, or to call `memset` over the whole allocation. This forces the kernel to back each page with physical memory and to set up the page table entries. After that, the callback's accesses are pure memory operations.

Stack memory deserves the same treatment. The audio thread's stack should be allocated at startup and pre-faulted. A stack that grows on demand will fault when a deep call chain crosses a guard page. The callback should not recurse, but plugin code sometimes does. A generous, pre-touched stack — 256 KB or more — is cheap insurance.

There are subtler memory hazards. Copy-on-write can cause faults if the process forks after the audio buffers are allocated; a `fork` in a real-time process is a bug. Transparent huge pages can be beneficial, but they can also cause latency spikes when the kernel compacts memory to create a huge page. If huge pages are used, they should be explicitly reserved with `hugetlbfs` and faulted in at startup, not left to the transparent mechanism. NUMA placement matters: the first touch determines which node owns the page, so the initialization should run on the same node as the audio thread. `numactl --membind` or `mbind` can enforce this.

Finally, the callback should not touch memory that belongs to another thread's cache line if that thread is writing to it. False sharing is not a fault, but it is a latency source: a cache line bouncing between cores costs tens to hundreds of cycles per access. The lock-free structures described in the next section are padded to avoid exactly this.

## Lock-Free Handoff: The Ring Buffer as Contract

The control plane and the data plane must communicate, but they cannot share a mutex. The standard solution is a single-producer, single-consumer (SPSC) ring buffer. The producer is a non-real-time thread — the UI, a network thread, a MIDI input thread — and the consumer is the audio callback. The buffer is allocated once, sized to a power of two, and never resized. The producer writes into the next free slot and then publishes the new write index with a release store. The consumer reads the write index with an acquire load, reads the available slots, and then publishes the new read index with a release store. No locks, no allocation, no unbounded loops.

The C++ code is small enough to show in full:

```cpp
#include <atomic>
#include <cstddef>
#include <vector>

template <typename T, size_t Capacity>
class SpscRing {
    static_assert((Capacity & (Capacity - 1)) == 0, "power of two");
public:
    bool push(const T& item) {
        const size_t write = writeIndex.load(std::memory_order_relaxed);
        const size_t next = write + 1;
        if (next - readIndex.load(std::memory_order_acquire) > Capacity)
            return false;
        buffer[write & (Capacity - 1)] = item;
        writeIndex.store(next, std::memory_order_release);
        return true;
    }

    bool pop(T& item) {
        const size_t read = readIndex.load(std::memory_order_relaxed);
        if (read == writeIndex.load(std::memory_order_acquire))
            return false;
        item = buffer[read & (Capacity - 1)];
        readIndex.store(read + 1, std::memory_order_release);
        return true;
    }

private:
    alignas(64) std::atomic<size_t> writeIndex{0};
    alignas(64) std::atomic<size_t> readIndex{0};
    alignas(64) T buffer[Capacity];
};
```

The `alignas(64)` on the indices is not decoration. Without it, the two atomics may share a cache line, and every producer store will invalidate the consumer's cache line, and vice versa. On a busy system, that false sharing can cost more than the actual work. The buffer itself is aligned to a cache line so that the producer and consumer do not fight over the same line at the wrap boundary.

The memory orders are the contract. The producer's `store` with `memory_order_release` ensures that the write to `buffer[write & mask]` is visible before the new index. The consumer's `load` with `memory_order_acquire` ensures that it sees the buffer contents after it sees the index. The relaxed loads of the local index are safe because only one thread writes each index. This pattern is the canonical SPSC queue, and it is correct on any hardware with a coherent cache, provided the compiler does not reorder the buffer access across the atomic operations. The acquire/release pair prevents that.

For parameter changes, a ring buffer of commands works well. Each command is a small, fixed-size struct — an opcode, a node ID, a parameter ID, a value. The UI thread pushes commands; the audio thread drains the queue at the start of each block and applies the changes. If the queue is full, the UI thread can either drop the command or coalesce it with a pending one. Dropping a parameter change is usually acceptable if the next change supersedes it; a volume knob that moves quickly will generate many intermediate values, and only the last one matters.

Some parameters need to be sample-accurate. A MIDI note-on at sample 137 of a 256-frame block should take effect at sample 137, not at the start of the block. The command struct then carries a sample offset, and the audio thread splits the block into sub-blocks at each event. This is still allocation-free: the events are preallocated, and the splitting is arithmetic.

A triple buffer is another useful primitive for state that is read frequently but written rarely — the current tempo, the sample rate, the transport position. The writer fills a back buffer and atomically swaps it with the front buffer; the reader reads the front buffer without locking. The swap is a single atomic exchange, and the reader may occasionally see a stale value, which is fine for a display or a slowly changing parameter. For parameters that must be exact, the command queue is the better choice.

The audio thread should never wait for the control plane. If the queue is empty, it does nothing. If the queue is full, the producer drops. The callback's execution time must not depend on whether the UI is busy or the network is slow. That is the whole point of the handoff: the real-time thread consumes a plan that is already complete, and the non-real-time thread prepares the next plan without ever blocking the consumer.

## Denormals, SIMD, and Other Arithmetic Hazards

Even with perfect scheduling and perfect memory, the arithmetic itself can betray the deadline. The most notorious culprit is denormal numbers — floating-point values smaller than the smallest normal magnitude. On x86, operations on denormals can be tens or hundreds of times slower than operations on normal numbers, because the hardware traps to microcode. A reverb tail that decays to silence will eventually produce denormals, and a plugin that does not flush them will see its CPU usage spike just when the signal is quiet.

The fix is to set the flush-to-zero (FTZ) and denormals-are-zero (DAZ) bits in the MXCSR register for the audio thread. On Linux, this can be done with `_mm_setcsr(_mm_getcsr() | 0x8040)`. On other platforms, the equivalent compiler flags (`-ffast-math` on GCC/Clang, `/fp:fast` on MSVC) enable FTZ and DAZ, but they also relax other floating-point rules. For audio, the usual approach is to enable FTZ/DAZ explicitly and leave the rest of the FP semantics alone. The setting is per-thread, so it must be applied on the audio thread, not just at startup on the main thread.

SIMD adds its own requirements. Aligned loads and stores are faster than unaligned ones on most architectures, and some instructions require alignment. The audio buffers should be allocated with `posix_memalign` or `std::aligned_alloc` to at least 16 bytes, preferably 32 or 64. The compiler can then generate aligned moves. If the buffer is not aligned, the code must use unaligned instructions, which on modern x86 are nearly as fast but on other architectures may be slower or may fault.

Transcendental functions — `sin`, `cos`, `exp`, `pow` — are not constant-time. Their cost depends on the input and on the implementation. A plugin that calls `std::sin` per sample is not necessarily wrong, but it is a latency risk. The standard mitigation is to use a precomputed wavetable or a polynomial approximation. For filters, the coefficients are usually computed once per block, not per sample, which amortizes the cost. For oscillators, wavetables with linear interpolation are the norm.

Branch prediction is less critical than it once was, but it still matters. A branch that is unpredictable — one that depends on the audio signal — can cost tens of cycles per misprediction. In a tight inner loop, that can be a significant fraction of the budget. Branchless arithmetic, or processing in blocks where the branch is hoisted out, is often worth the effort. The compiler cannot always do this automatically, especially when the code is written as a per-sample loop with conditionals.

Finally, the callback must be wary of the C++ standard library. `std::pow`, `std::sqrt`, `std::log` are not guaranteed to be real-time safe. Some implementations may set `errno`, which is a thread-local write but still a memory access; others may call into the kernel for exceptional cases. The safest path is to use the compiler builtins (`__builtin_sqrt`) or a well-tested DSP library that documents its real-time behavior.

## The Boundary: What the Callback May Call

The callback is not a general-purpose function. It is a boundary between the real-time world and the rest of the program, and everything that crosses that boundary must be prepared in advance. The graph of nodes, the buffers, the parameter values, the MIDI events — all of it must be in place before the callback runs. The callback's job is to execute the plan, not to make decisions that require allocation, I/O, or coordination.

This means the audio engine needs a control plane that is separate from the data plane. The control plane runs on ordinary threads: it loads plugins, connects nodes, handles file I/O, and responds to the UI. When it changes something that affects audio, it packages the change into a command and pushes it into a lock-free queue. The data plane — the callback — drains the queue, applies the changes to its internal state, and then processes the block. If the queue is empty, the callback does nothing extra.

The graph itself should be immutable during a block. If the user adds a node, the control plane builds a new graph, prepares it, and then hands it to the audio thread through a single atomic pointer swap. The audio thread uses the old graph for the current block and the new graph for the next one. The old graph is not freed until the control plane knows the audio thread is done with it, which can be determined with a generation counter or a hazard pointer. This pattern — build, publish, retire — is the same as any lock-free data structure, and it keeps the callback free of allocation and deallocation.

Diagnostics are part of the boundary. The callback should record the maximum execution time, the number of xruns, and the number of dropped commands, but it should not log them. It can store them in atomics or in a preallocated ring buffer that a non-real-time thread reads later. A `printf` in the callback is a bug, even if it only happens on an error path, because the error path is exactly when the system is already under stress.

The discipline is not about avoiding all complexity. It is about putting complexity where it can be handled without a deadline. The callback is the simplest part of the system: a loop over samples, a few arithmetic operations, a few atomic loads. Everything else — the UI, the file loading, the network sync, the plugin scanning — happens elsewhere, on threads that are allowed to block. The real-time callback is the one place where blocking is not an option, and the entire architecture exists to keep it that way.

## Measuring the Deadline: Xruns, Histograms, and the Shape of Latency

An audio engine that has never been measured is an audio engine that has never been tested. The callback contract is a claim about worst-case behavior, and worst-case behavior is invisible in a debugger or in a profiler that averages over seconds. It is visible in histograms, in counters, and in the shape of the tail.

The first counter is the xrun. In ALSA, an xrun is an overrun or underrun of the PCM ring; in JACK, it is a deadline miss reported by the server. The count matters, but it is a lagging indicator. By the time an xrun occurs, the system has already failed. A better instrument is the callback duration: record the timestamp at entry, the timestamp at exit, and store the difference. `clock_gettime(CLOCK_MONOTONIC_RAW)` is served by the vDSO on Linux and does not enter the kernel, so it is safe to call from the audio thread. The result should be accumulated into a preallocated histogram, not logged. Logging is I/O, and I/O is forbidden.

The second instrument is lateness: the difference between the time the callback actually started and the time it was supposed to start. If the device period is 2.67 ms, the callback is expected at `last_start + 2.67 ms`. The difference is the sum of interrupt latency, scheduler latency, and any time the thread spent runnable but not running. A histogram of lateness separates the two failure modes: a callback that starts on time but runs too long is a DSP problem; a callback that starts late is a scheduling problem. The remedies are different.

The shape of these histograms is usually bimodal. One mode sits near zero, where the callback starts promptly and the data is in cache. A second mode sits tens or hundreds of microseconds later, where the callback had to wait for a cache line, a C-state exit, or an interrupt handler. The tail can extend into milliseconds. A mean is useless here. The number that matters is the 99.9th percentile, or better, the maximum over a long run. A graph that averages 0.8 ms but has a 4 ms tail is not a 0.8 ms graph; it is a 4 ms graph with a misleading average.

Tools exist for measuring the system underneath the application. `cyclictest` from `rt-tests` measures the latency between a timer expiry and the wakeup of a real-time thread. Running it with `-m -p80 -i1000 -h400` for hours on the target machine will show whether the kernel can meet a 1 ms deadline. `hwlatdetect` looks for hardware-induced latency, such as SMIs. `ftrace` with the `wakeup_rt` tracer shows the path from interrupt to wakeup. `perf sched latency` summarizes scheduling delays. `bpftrace` can instrument custom probes. These tools have overhead and should not run during a performance, but they are indispensable when diagnosing a system that cannot meet its deadline.

Production instrumentation should be minimal and lock-free. The callback can increment atomic counters for xruns, maximum callback duration, maximum lateness, dropped commands, and denormal flushes. It can write each block's duration into a preallocated ring buffer that a non-real-time thread drains and summarizes. The UI can then display a real-time histogram without ever calling into the audio thread. This is the same separation as the command queue: the real-time thread publishes, the control thread consumes.

Testing must include load. A system that meets its deadline on an idle machine may fail when the CPU is busy. Run `stress-ng --cpu 0 --io 4 --vm 2` in the background while the audio engine runs, and watch the histogram. Run for hours, not minutes, so that thermal throttling and background maintenance have time to appear. If the tail grows over time, the problem is likely power management, memory fragmentation, or a leak in a non-real-time thread that is slowly consuming CPU.

## The Driver Stack Is Part of Your Budget

The callback does not begin at the first line of application code. It begins at the hardware interrupt, and everything between the interrupt and the callback is part of the deadline. The driver is not a passive pipe. It has its own interrupt handler, its own locks, and its own buffering strategy. If the driver takes 500 microseconds to acknowledge the device and wake the application, the application has 500 microseconds less than the period size suggests.

On Linux, ALSA is the usual path. The driver's interrupt handler calls `snd_pcm_period_elapsed`, which updates the ring position and wakes any thread waiting on the PCM. If the kernel is built with `CONFIG_PREEMPT_RT`, the interrupt handler may be threaded, which can improve determinism by allowing the handler to be scheduled like a task. The `threadirqs` kernel parameter forces all IRQs to be threaded. This is not a panacea: it adds a context switch, but it also makes the latency more predictable. The `snd-usb-audio` driver has module parameters such as `nrpacks` that control how many packets are batched per URB; smaller values reduce latency but increase interrupt load. The `snd-hda-intel` driver has `bdl_pos_adj` and `position_fix` parameters that affect how the DMA position is reported.

USB audio deserves special attention because it is the most common interface for home studios. USB isochronous transfers are scheduled by the host controller in microframes of 125 microseconds for high-speed devices. The device sends feedback to adjust the host's rate. The driver buffers several microframes to absorb jitter. The resulting latency is not simply the buffer size divided by the sample rate; it includes the USB scheduling interval and the driver's internal queue. A 64-frame buffer at 48 kHz is 1.33 ms, but the USB stack may add another millisecond or more. If the interface is on a shared USB controller with a disk or a network adapter, the interrupt latency can spike. The fix is to put the audio interface on its own controller, or at least on its own root hub, and to steer the controller's IRQ to a dedicated core.

CoreAudio on macOS presents a different shape. The HAL runs a real-time thread and calls the application's IOProc with a buffer list. The buffer size is set by the device and can be queried with `kAudioDevicePropertyBufferFrameSize`. The HAL also reports a safety offset and a device latency; these must be added to the software latency to get the true round-trip. If the device's sample rate differs from the graph's sample rate, the HAL inserts a resampler, which adds both latency and CPU. The fix is to run the graph at the device's nominal rate, or to use a high-quality resampler outside the callback.

WASAPI on Windows has two modes. Shared mode goes through the system audio engine, which mixes all applications and resamples to the device rate. The latency is typically tens of milliseconds and is not suitable for live monitoring. Exclusive mode bypasses the engine and gives the application direct access to the device. Event-driven exclusive mode uses `AUDCLNT_STREAMFLAGS_EVENTCALLBACK` and an event handle; the audio thread waits on the event, which is a blocking call, so the wait must happen outside the callback. The callback itself is invoked by the audio engine. `IAudioClient3::InitializeSharedAudioStream` allows smaller buffers in shared mode, but exclusive mode is still the standard for low latency. The thread should call `AvSetMmThreadCharacteristics` with the `Pro Audio` task and `AvSetMmThreadPriority` with `AVRT_PRIORITY_CRITICAL`.

ASIO is a proprietary driver model that bypasses much of the OS audio stack. It is common in professional Windows audio. The ASIO driver runs in kernel mode or as a user-mode driver with a real-time thread. The application's buffer switch callback is called by the driver. ASIO's advantage is low latency and direct hardware access; its disadvantage is that it is not portable and that a buggy driver can crash the system.

Network audio adds another layer. AES67, AVB, and Dante transport audio over Ethernet. The network stack is not real-time, so the application must use a dedicated NIC, hardware timestamping, and traffic shaping. PTP provides a common clock. The receiver maintains a jitter buffer to absorb packet delay variation. The buffer must be large enough to cover the worst-case network delay, but small enough to keep latency low. Packet loss is handled by forward error correction or by repeating packets. The audio callback in a network audio application is often just a consumer of a jitter buffer that is filled by a separate thread.

## Hosting Third-Party Code Without Losing the Deadline

A plugin is arbitrary code. It may allocate, lock, block, or crash. The plugin API contract says that the process function must be real-time safe, but the host cannot enforce that contract in-process. The only robust strategy is to treat the plugin as untrusted and to put as much distance as possible between the plugin and the audio thread.

The first line of defense is to call all lifecycle functions outside the callback. `initialize`, `activate`, `setActive`, `resume`, and `suspend` may allocate, open files, or wait on locks. They belong on the control thread. The callback should only call `process`. If a plugin needs to change its internal state, it should do so through a lock-free parameter queue that the host drains at the start of the block. The host should preallocate all buffers the plugin will use, including the maximum block size and the maximum number of channels. If the plugin allocates internally, that is its problem, but the host can at least avoid adding its own allocations.

The second line is to validate the plugin's real-time behavior before it is used in a session. A plugin scanner can run the plugin in a separate process, call `process` with a synthetic signal, and measure the execution time. If the plugin allocates or blocks, the scanner can flag it. This does not guarantee correctness, but it catches the worst offenders. Some hosts go further and run plugins out-of-process entirely. The plugin runs in a separate process with its own real-time thread. The host and the plugin communicate through shared memory ring buffers. The host's audio thread writes input to the ring, signals the plugin process, and reads the output from the previous block. It never waits. If the plugin process misses its deadline, the host can substitute silence or bypass the plugin. This adds one block of latency, but it provides crash isolation and prevents a misbehaving plugin from taking down the audio engine.

CLAP, VST3, AU, and LV2 all have different conventions for parameter changes. CLAP uses events with sample offsets. VST3 uses `IParameterChanges` and `ProcessData`. AU uses `AudioUnitParameterEvent`. LV2 uses `LV2_Atom_Sequence`. In every case, the host should queue the events on the control thread and apply them at the correct sample offset in the callback. The callback should not call any function that might allocate to parse the events; the events should be in a preallocated, fixed-size format.

Plugin latency must be compensated. A plugin that introduces 128 samples of delay must be reported to the host, and the host must delay the other paths by the same amount. The delay lines must be preallocated at the maximum latency the graph can have. If a plugin's latency changes while the graph is running, the host must reconfigure the delay lines. That reconfiguration should happen on the control thread, and the audio thread should switch to the new graph atomically.

Plugin crashes are the hardest case. If the plugin is in-process, a crash takes down the host. There is no way to recover the audio thread. Out-of-process hosting is the only real solution, but it is complex and adds latency. Some hosts use a hybrid approach: trusted plugins run in-process, untrusted plugins run out-of-process. The decision is made by the user or by a reputation system. The audio thread does not care; it sees the same interface either way.

## Graph Execution: Topological Order, In-Place Processing, and Buffer Reuse

A graph is not a data structure the callback should walk. Walking a graph means following pointers, checking node types, and recursing through connections. Each of those operations is cheap in isolation, but their cost is data-dependent and their worst case is not bounded by anything the callback controls. The control thread should compile the graph into an execution plan: a flat array of node records, each containing a process function, input and output buffer indices, a pointer to the node's parameter state, and any latency the node introduces. The callback then executes a for loop over that array. The loop has a known length, the accesses are sequential, and the only indirect branches are the plugin process calls themselves.

Compilation happens on the control thread. It includes cycle detection, topological sorting, buffer assignment, latency compensation, and validation that every node's maximum block size and channel count fit the preallocated buffers. None of that work belongs in the callback. When the graph changes, the control thread builds a new plan, initializes it completely, and publishes it with a single atomic pointer store. The audio thread loads the plan pointer once at the start of each block and uses that plan for the whole block. The old plan is not freed until the control thread can prove that no callback still references it. A generation counter is sufficient: the audio thread stores the generation it is using at block boundaries, and the control thread waits until the generation has advanced past the retired plan before freeing it. This is cheaper and more predictable than hazard pointers, because the audio thread performs one relaxed store per block and never participates in reclamation.

Topological order is necessary but not sufficient. The plan should also group nodes to improve locality. Nodes that consume each other's output should be adjacent in the array, so that the output buffer is still in cache when the consumer reads it. The compiler can compute a depth-first order and then topologically sort within that order, or it can use a simple heuristic: process nodes in the order they were added, but reorder when a consumer is adjacent to its producer. The goal is not optimal scheduling; it is reducing the number of cache misses in the callback. A graph with a hundred nodes and a hundred buffers will miss cache constantly unless the plan is arranged with locality in mind.

Buffer assignment is the part of graph compilation that most often gets neglected. The naive approach allocates a separate buffer for every connection. That wastes memory, evicts useful data from cache, and increases the number of pages the audio thread touches. A better approach treats buffers as registers: compute the lifetime of each node output, from the point it is produced to the last node that consumes it, and assign buffer slots so that no two live values share a slot. This is liveness analysis, the same idea a compiler uses for register allocation. The result is a pool of buffer slots sized to the maximum number of simultaneously live buffers, not to the number of nodes. The pool is allocated once, at the maximum block size and channel count, and never resized.

In-place processing is a further optimization, and it requires care. A node may write its output into the same buffer as its input if the input is not needed after the node runs. That condition holds when the input buffer has exactly one consumer, the node itself, and when the plugin reports that it supports in-place processing. If the input has multiple consumers, or if a later node needs the original input, in-place processing corrupts data. The plan compiler should mark each node as in-place capable or not, and should alias buffers only when the liveness analysis proves it safe. Aliasing is not an optimization the callback can decide at runtime; it must be encoded in the plan.

Buffer reuse across blocks is equally important. The pool is persistent, so the callback does not allocate. But the callback also should not clear the entire pool at the start of every block. Clearing a 2048-frame, 64-channel pool costs memory bandwidth that could be spent on DSP. Instead, each node should write every sample it produces, and summing nodes should clear only their accumulator buffers before adding. A node that produces silence should write silence into its output, not assume the buffer is already zero. The only global zero buffer should be a small, preallocated silence buffer used for unconnected inputs, and it should be replicated per channel only as far as needed.

Channel layout is another place where the callback can waste time. The internal graph should use planar floating-point buffers: one contiguous array per channel, with a fixed maximum channel count. Interleaved formats force per-sample index arithmetic and make SIMD loads awkward. The device edge converts between the internal planar format and whatever the driver expects, using preallocated staging buffers. The conversion loop is bounded by the block size and channel count, and it can be vectorized. The callback should not compute `channel * frames + frame` in an inner loop if a channel pointer can be hoisted out.

Latency compensation belongs in the plan. If a plugin reports 128 samples of latency, every parallel path that does not pass through that plugin must be delayed by 128 samples before it is summed. The compiler can insert delay nodes or adjust the read offsets of the summing nodes. The delay lines are allocated at the maximum latency the graph can have, which is the sum of the worst-case latencies along any path. If a plugin changes its latency while the graph is running, the control thread builds a new plan with new delay lines and publishes it atomically. The callback never resizes a delay line.

Sample-accurate events require splitting the block. The control thread pushes parameter and MIDI events into a queue, each with a sample offset relative to the start of the block. The callback drains the queue at the start of the block into a preallocated, fixed-size event array. It then processes the block in sub-blocks: from the current offset to the next event offset, then apply the event, then continue. The number of sub-blocks is bounded by the maximum number of events per block, which is a compile-time constant. If the queue overflows, the producer drops or coalesces events; the callback does not grow the array. Sorting the events is acceptable if the array is small, but the producer can also insert them in order or bucket them by block. The important property is that the callback's work is bounded by the event limit, not by how fast the user moves a slider.

Parallel graph execution is tempting when the graph is large and the machine has many cores. It is also a source of deadline risk. A parallel audio graph needs worker threads at real-time priority, a fork-join barrier at the end of each block, and a scheduling strategy that does not allocate or block. Workers can spin on an atomic counter, but a spin wait is only safe if every worker is guaranteed to make progress. If one worker is preempted, the others may spin until the deadline expires. Work stealing adds queues and atomic operations; it does not remove the fundamental problem that the slowest worker determines the block time. Parallelism helps only when the graph has enough independent work to fill the cores and when the critical path is shorter than the serial execution time. For small blocks, the synchronization overhead usually exceeds the gain. A single real-time thread is the default for good reason; parallel execution should be opt-in, measured, and limited to graphs where the critical path is demonstrably the bottleneck.

## Clock Domains: Sample Time, Wall Time, and the Drift Problem

Audio time is counted in samples. Wall time is counted in seconds by a different oscillator. The two are never exactly equal. A device that claims 48,000 Hz is running at some actual rate determined by a crystal, temperature, and manufacturing tolerance; the error is typically tens of parts per million, which is a few seconds per day. That error is small enough to ignore in a playlist and large enough to destroy a long-running synchronization scheme that assumes nominal rates are exact.

The callback should treat the sample position as the master clock for everything musical. A monotonic 64-bit frame counter, incremented by the number of frames in each block, is enough. It does not drift against the device, because it is derived from the device's own consumption. It wraps after centuries at audio rates. Automation, tempo changes, MIDI scheduling, and transport position should all be expressed in sample offsets from that counter, not in wall-clock seconds. The callback should not call `clock_gettime` to decide when to start a note; it should compare sample positions. `clock_gettime(CLOCK_MONOTONIC_RAW)` is useful for diagnostics, for measuring callback lateness, and for correlating audio events with external logs, but it is not the timebase for the audio graph.

Tempo mapping is the practical consequence. A tempo of 120 beats per minute at 48 kHz means 24,000 samples per beat, but only if the tempo is constant. With a tempo map, the relationship between samples and musical ticks is piecewise linear. The control thread can precompute a segment table: each segment stores a start sample, a start tick, and a slope in ticks per sample. The callback converts a sample position to a tick by finding the segment and doing one multiply-add. The segment table is fixed-size and swapped atomically with the plan. The callback does not compute tempo from wall time, and it does not divide by a floating-point tempo per sample if a fixed-point slope will do. The result is that a click track stays aligned with the audio even after hours of playback, because both are driven by the same frame counter.

Multiple devices introduce real drift. A duplex interface uses one clock for both input and output, so the input and output sample positions advance together. Two separate devices, or an aggregate device built from separate hardware, have independent clocks. Even if both are nominal 48 kHz, their actual rates differ. If the application reads from one and writes to the other without compensation, the input buffer will slowly fill or drain. A large buffer hides the problem for a while; eventually it overflows or underflows. The only stable solutions are to synchronize the devices to a common clock, to use an asynchronous sample rate converter with an adaptive ratio, or to drop or duplicate samples occasionally. The last option is audible, so it is a last resort.

An adaptive resampler measures the long-term ratio between the producer and consumer sample counts and adjusts its conversion ratio slowly. The measurement must be low-pass filtered, because packet timing and scheduling jitter produce short-term variations that are not clock drift. The resampler itself must be real-time safe: preallocated state, bounded work per block, no allocation. It adds latency and cost, but it is the standard answer when the hardware cannot be synchronized. The control thread can compute the drift estimate and publish a new ratio; the callback applies it with a smoothing filter so that the pitch does not jump.

Network audio adds a grandmaster clock and a PTP servo, but the principle is the same. The receiver's sample counter is disciplined to the network clock, and a jitter buffer absorbs packet delay variation. The buffer must be large enough to cover the worst-case network delay and small enough to keep latency acceptable. The audio callback consumes from the jitter buffer; a separate network thread fills it. If the buffer runs dry, the callback outputs silence rather than blocking. If it overflows, the network thread drops the oldest packets. The callback never waits for the network.

Device changes are control-plane events. When the user changes the sample rate, unplugs a device, or switches to a different interface, the control thread stops the old stream, builds a new plan with new buffers and a new frame counter origin, and publishes it. The callback should see a clean transition at a block boundary, not a partially initialized device. If the device disappears without warning, the callback may be called one last time with an invalid state; it should output silence and let the control thread tear down the stream. The deadline is not a reason to ignore hotplug; it is a reason to keep hotplug out of the callback.

Timestamps from MIDI and other external sources need conversion. A MIDI input driver may deliver a timestamp in microseconds since some epoch. The control thread converts that timestamp to an estimated sample position using the current mapping between monotonic time and the frame counter, then computes an offset relative to the block being processed. If the timestamp is in the past, the event is applied at the start of the block. If it is beyond the current block, it is queued for a later block. The mapping is an estimate, and it will be off by the driver's timestamping latency, but it is better than applying every event at a block boundary. The callback should clamp the offset to the block range and never wait for a future timestamp.

The discipline is the same across all of these cases. Sample time is the authority for audio. Wall time is an observer, useful for diagnostics and for correlating external events, but not for deciding when a sample should be produced. The callback advances the frame counter, applies events at sample offsets, and never asks the operating system what time it is in order to meet its deadline.
