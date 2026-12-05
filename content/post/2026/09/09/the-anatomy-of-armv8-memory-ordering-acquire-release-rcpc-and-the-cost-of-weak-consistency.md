---
title: "The Anatomy of ARMv8 Memory Ordering: Acquire/Release, RCpc, and the Cost of Weak Consistency"
description: "A deep dive into the ARMv8-A memory model, acquire/release semantics, RCpc, barriers, litmus tests, and the practical cost of weak consistency for lock-free and systems code."
date: "2026-09-09"
author: "Leonardo Benicio"
tags: ["arm64","memory-model","concurrency","lock-free","systems-programming","parallel-computing"]
categories: ["Computer Science","Systems Design","Parallel Computing"]
draft: false
cover: "https://cdn.lbenicio.dev/static/images/blog/the-anatomy-of-armv8-memory-ordering-acquire-release-rcpc-and-the-cost-of-weak-consistency-2026-09-09.jpg"
coverAlt: "Technical diagram of ARMv8 memory ordering showing multiple CPU cores, load and store queues, acquire and release ordering paths, and cache coherence interactions."
---

# The Anatomy of ARMv8 Memory Ordering: Acquire/Release, RCpc, and the Cost of Weak Consistency

ARMv8-A is now the default architecture for phones, tablets, laptops, embedded controllers, and a growing share of cloud servers. Apple silicon, AWS Graviton, Ampere Altra, and countless SoCs all execute the same broad instruction set and, more importantly for systems programmers, the same weak memory model. If you have spent years writing concurrent code for x86-64, you have internalized a set of assumptions that are simply false on ARMv8. The most dangerous of those assumptions is that a store becomes visible to other threads in program order, or that a load cannot be reordered with a later load. On ARMv8, both can happen unless you use the right instructions, atomics, or barriers.

This article examines the ARMv8-A memory model as it matters to people who build runtimes, kernels, databases, lock-free data structures, and high-performance networking stacks. It is not an introduction to `volatile` or to C++ atomics. It assumes you already know what a data race is, why `memory_order_relaxed` exists, and why a release store paired with an acquire load creates a happens-before edge. The goal is to explain what ARMv8 actually guarantees, where it is weaker than x86 TSO, what RCpc means, and why the cost of ordering is not just a theoretical concern. We will look at the model from the perspective of litmus tests, instruction semantics, and real implementation trade-offs.

## Why ARMv8 is not x86 TSO

x86-64 implements a memory model known as Total Store Order, or TSO. TSO is not sequential consistency, but it is strong enough that many programmers treat it as if it were. In TSO, loads are not reordered with other loads, stores are not reordered with other stores, and a load may be reordered with an older store to a different address. That last allowance is what makes store buffering possible: a core can execute a load before an earlier store has drained from its store buffer and become globally visible. But TSO forbids store-store reordering. If a thread executes `x = 1; flag = 1;`, no other thread can observe `flag == 1` and then read `x == 0` in a way that violates the intended publication order, provided the reader uses a data dependency or a fence in the usual way. On x86, the store to `flag` cannot become visible before the store to `x`.

ARMv8-A makes no such promise. Its memory model is weak, meaning that the hardware is allowed to reorder memory accesses aggressively as long as explicit ordering operations are respected. A plain store followed by another plain store can be observed out of order by another core. A plain load followed by another plain load can also be observed out of order. This is not a bug or a rare corner case. It is the architecture. The reason is performance: by allowing the load/store units and the memory subsystem to reorder operations, ARM cores can hide latency, keep more requests in flight, and avoid unnecessary stalls. The cost is that software must tell the hardware when ordering matters.

The ARMv8 model is sometimes described as other-multi-copy atomic, or OMA. In an OMA model, a store becomes visible to all other observers at the same time, but the storing thread may observe its own store earlier. This is weaker than a fully multi-copy atomic model, where a store becomes visible to everyone, including the writer, at the same logical instant. The distinction matters for subtle litmus tests involving three or more threads. For most everyday lock-free code, the practical takeaway is simpler: on ARMv8, you cannot rely on program order for plain memory accesses across threads. You need acquire/release semantics, barriers, or both.

## The ARMv8 memory model in one sentence

The ARMv8-A memory model is an axiomatic model. It defines a set of relations over memory events, such as program order, reads-from, coherence order, and dependencies, and then specifies which combinations of those relations are allowed. This is different from an operational model that describes microarchitectural buffers and queues. The axiomatic style is precise and tool-friendly, but it can be hard to reason about informally. A useful one-sentence summary is this: ARMv8 preserves dependencies and explicit ordering operations, but it does not preserve program order for independent plain loads and stores. If two memory accesses are independent and neither is ordered by an acquire, a release, a barrier, or a dependency, the hardware may reorder them.

That summary is not a formal definition, but it captures the mental model you need. When you write `a = 1; b = 1;` with plain stores, you have not told the hardware that `a` must be visible before `b`. When you write `ldar` or a release store, you have. When you write a plain load and then another plain load, the hardware may issue them in any order it finds convenient. When you use an acquire load, you create a boundary: subsequent memory accesses cannot be reordered before the acquire. When you use a release store, you create a boundary in the other direction: prior memory accesses cannot be reordered after the release.

## Acquire and release semantics

In C and C++, acquire and release are expressed through atomic operations with `memory_order_acquire` and `memory_order_release`. On ARMv8, these map to specific instructions. A load-acquire maps to `LDAR` on ARMv8.0 and ARMv8.1, or to `LDAPR` on ARMv8.3 and later when the compiler knows that the weaker RCpc semantics are sufficient. A store-release maps to `STLR`. These instructions are not full memory barriers. They do not drain every buffer or stall the entire pipeline. They provide ordering only in the direction required by the semantics: a release store orders prior memory accesses before the store, and an acquire load orders subsequent memory accesses after the load.

The distinction between `LDAR` and `LDAPR` is important. ARMv8.0 defined `LDAR` and `STLR` with what is often called RCsc semantics: release consistency with sequential consistency for acquire/release operations. RCsc is stronger than the C++ memory model requires. In particular, RCsc imposes additional ordering between acquire and release operations that C++ does not demand. ARMv8.3 introduced `LDAPR`, which provides RCpc semantics: release consistency with processor consistency. RCpc is closer to the C++ acquire/release model. It still orders subsequent accesses after an acquire load, but it does not add the extra sequential-consistency-like constraints of RCsc. For code that only needs C++ acquire/release, `LDAPR` can be cheaper. For code that relies on the stronger ordering of `LDAR`, replacing it with `LDAPR` can introduce bugs.

A release store ensures that all prior memory accesses in program order become visible before the release store itself. An acquire load ensures that all subsequent memory accesses in program order happen after the acquire load. When a release store is read by an acquire load that reads the stored value, the two operations synchronize-with each other. This creates a happens-before edge from everything before the release to everything after the acquire. That edge is the foundation of lock-free publication, reference counting, read-copy-update, and almost every other concurrent algorithm that does not use a mutex.

## Barriers: DMB, DSB, and ISB

Before acquire/release instructions became the preferred tool, ARM programmers used explicit barriers. The most important is `DMB`, the data memory barrier. `DMB` does not wait for memory accesses to complete. It orders memory accesses that appear before it in program order with respect to memory accesses that appear after it. There are variants for different domains: `DMB SY` for the full system, `DMB ISH` for the inner shareable domain, `DMB OSH` for the outer shareable domain, and so on. There are also specialized forms such as `DMB ST`, which orders stores with stores, and `DMB LD`, which orders loads with loads. These specialized barriers can be cheaper than a full `DMB SY` because they constrain fewer operations.

`DSB`, the data synchronization barrier, is stronger. It waits until all explicit memory accesses before it have completed. It is often used in instruction cache maintenance, page table updates, and device driver code where you need to know that a write has actually reached a point of coherence. `ISB`, the instruction synchronization barrier, flushes the pipeline and ensures that subsequent instructions are fetched after the barrier. It is not a memory barrier in the same sense, but it is often used alongside `DSB` when changing translation tables or self-modifying code.

In modern lock-free code, `DMB` is usually a fallback. Acquire/release instructions are more precise and often faster. But `DMB` still appears in places where the hardware does not provide a suitable acquire/release instruction, or where the ordering requirement does not fit the acquire/release pattern. For example, a full fence between two relaxed stores may be expressed as `DMB ST` or as a release store followed by an acquire load, depending on the exact semantics needed. The cost of `DMB` can be significant because it may drain store buffers and prevent the core from overlapping memory operations. On a contended cache line, a `DMB` can turn a fast path into a stall.

## Litmus tests and the ARM memory model

Litmus tests are small concurrent programs with a fixed set of possible outcomes. They are the standard way to explore weak memory models. Tools such as `herd7` and `litmus7` can simulate or run these tests against a formal model or real hardware. Even if you never use those tools directly, understanding a few classic litmus tests is the best way to build intuition for ARMv8.

The message-passing test, often called MP, is the canonical example. Thread 0 writes `x = 1`, then writes `flag = 1`. Thread 1 reads `flag`, then reads `x`. On a sequentially consistent machine, if Thread 1 reads `flag == 1`, it must read `x == 1`. On ARMv8 with plain accesses, Thread 1 can read `flag == 1` and `x == 0`. The store to `flag` can become visible before the store to `x`. To forbid that outcome, Thread 0 must use a release store for `flag`, and Thread 1 must use an acquire load for `flag`. With release/acquire, the outcome `flag == 1, x == 0` is forbidden. This is exactly the pattern used to publish a data structure to another thread.

The store-buffering test, or SB, is another classic. Thread 0 writes `x = 1` and then reads `y`. Thread 1 writes `y = 1` and then reads `x`. The outcome where both reads return 0 is allowed on x86 TSO and on ARMv8. It is allowed because each thread's load can execute before its own store becomes visible to the other thread. SB is a good reminder that even x86 is not sequentially consistent. It is not a good test for distinguishing ARMv8 from x86.

The load-buffering test, or LB, is different. Thread 0 reads `x` into `r1` and then writes `y = 1`. Thread 1 reads `y` into `r2` and then writes `x = 1`. On ARMv8, the outcome where both reads return 1 is allowed. On x86 TSO, load-load ordering forbids that outcome. LB illustrates why ARMv8 is weaker than x86 in a way that matters for algorithms that use two independent flags or sequence counters. If you port a lock-free algorithm from x86 to ARM, you may need to add acquire/release operations where x86 needed none.

There are many more litmus tests: independent reads of independent writes, write-to-read causality, read-to-write causality, and so on. The details are subtle, but the pattern is consistent. ARMv8 allows more behaviors than x86 TSO. If your algorithm depends on ordering that is not explicitly requested, it may be broken on ARMv8 even if it passes every test on x86.

## The cost of weak consistency in practice

Weak consistency is not free. It shifts the burden from the hardware to the software. On x86, the hardware enforces a relatively strong model, and the cost is paid in silicon: store buffers, load queues, and coherence protocols are designed to preserve TSO. On ARMv8, the hardware is simpler in that respect, but the software must insert ordering operations where needed. Those operations have a cost. An acquire load or release store is not as expensive as a full fence, but it still constrains the load/store unit. On a contended cache line, the cost can be dominated by cache-line ping-pong rather than by the ordering instruction itself.

The practical cost depends on the workload. In a single-threaded program, acquire/release instructions are nearly free because there is no other core to observe reorderings. In a highly contended lock-free queue, the cost of the ordering operations can be a significant fraction of the total time. This is why ARMv8.3 introduced `LDAPR` and why compilers are careful about when to use it. If your code only needs C++ acquire semantics, `LDAPR` may be sufficient and cheaper than `LDAR`. If your code relies on the stronger RCsc behavior of `LDAR`, using `LDAPR` can be a correctness bug.

Another cost is complexity. Weak memory models are harder to reason about, harder to test, and harder to debug. A bug caused by a missing acquire can be timing-dependent and may only appear on specific hardware revisions. Tools like ThreadSanitizer can detect data races and some happens-before violations, but they do not model all weak-memory behaviors. Formal tools like `herd7` can explore the model exhaustively for small litmus tests, but they do not scale to full applications. The result is that systems programmers must rely on disciplined use of atomics, code review, and targeted stress testing on real ARM hardware.

## What this means for systems code

If you maintain a kernel, a hypervisor, a database, a networking stack, or a language runtime, you cannot treat ARMv8 as a faster x86. You must audit every lock-free algorithm for missing acquire/release operations. Publication patterns need release stores and acquire loads. Reference counting needs acquire/release or fences. Seqlocks, read-copy-update, and hazard pointers all have architecture-specific considerations. Even something as simple as a flag that indicates initialization must be published with release semantics if another thread will read it with acquire semantics.

The good news is that C and C++ atomics provide a portable way to express the required ordering. If you write `std::atomic<int> flag; flag.store(1, std::memory_order_release);` and `flag.load(std::memory_order_acquire)`, the compiler will emit the right instructions for ARMv8. The bad news is that not all code uses atomics correctly. Legacy code often relies on `volatile`, compiler barriers, or plain accesses that happened to work on x86. On ARMv8, those shortcuts are not enough. The hardware can and will reorder plain accesses.

In the next sections, we will examine specific patterns in detail: how acquire/release maps to ARMv8 instructions, how RCpc changes the cost model, how barriers interact with the cache coherence protocol, and how to test memory-ordering assumptions on real ARM hardware. We will also look at common lock-free idioms, including publication, reference counting, and sequence locks, and identify where ARMv8 requires more than x86 TSO. The goal is not to make you afraid of ARMv8. The goal is to make the model explicit so that you can write code that is correct on both architectures without paying for ordering you do not need.

## RCpc vs RCsc: The SB+rel+acq Litmus Test

The difference between RCsc and RCpc is not academic. It shows up in a litmus test that looks almost identical to store buffering, but with release and acquire annotations. You already saw the plain SB test. Now consider SB+rel+acq:

```
Thread 0:
  STLR x = 1
  LDAR y -> r0

Thread 1:
  STLR y = 1
  LDAR x -> r1
```

On ARMv8.0, `STLR` and `LDAR` have RCsc semantics. On ARMv8.3 and later, `LDAPR` can replace `LDAR` to provide RCpc semantics. The question is whether the outcome `r0 == 0 && r1 == 0` is allowed.

Under RCsc, that outcome is forbidden. The reason is that RCsc gives acquire and release operations a kind of sequential consistency with respect to each other. They are totally ordered in a way that is consistent with program order. If both loads read zero, then Thread 0's `LDAR y` must be ordered before Thread 1's `STLR y = 1`, because it read the old value. Similarly, Thread 1's `LDAR x` must be ordered before Thread 0's `STLR x = 1`. But program order in Thread 0 says `STLR x = 1` comes before `LDAR y`, and program order in Thread 1 says `STLR y = 1` comes before `LDAR x`. Putting these together gives a cycle: `STLR x = 1` < `LDAR y` < `STLR y = 1` < `LDAR x` < `STLR x = 1`. No total order can satisfy that, so RCsc forbids the outcome.

Under RCpc, the outcome is allowed. RCpc does not impose a total order on acquire and release operations. It still orders subsequent accesses after an acquire, and prior accesses before a release, but it does not order an acquire load with a later release store in a way that creates the cycle above. In the C++ memory model, acquire and release have exactly these RCpc-like semantics. That is why C++ code that only needs acquire/release can use `LDAPR` on ARMv8.3+ without changing its meaning. The extra strength of `LDAR` is not required by the C++ standard.

This matters in practice because `LDAPR` can be cheaper than `LDAR`. The hardware does not need to maintain the stronger ordering between acquire and release operations, so it can overlap more memory accesses. But if your algorithm relies on the RCsc behavior, replacing `LDAR` with `LDAPR` can introduce a subtle bug. For example, some sequence-lock or seqlock implementations use acquire and release operations as lightweight fences in both directions. If the algorithm assumes that an acquire load followed by a release store cannot be reordered with another thread's release store followed by an acquire load, then RCpc is not enough. You need `LDAR` or an explicit `DMB`.

The lesson is to know which semantics your code actually requires. If you are implementing a standard mutex, a simple publication pattern, or a reference count, RCpc is usually sufficient. If you are building a custom synchronization primitive that uses acquire and release as general-purpose ordering operations, you may need the stronger RCsc behavior. The ARMv8.3 `LDAPR` instruction is a tool, not a drop-in replacement for `LDAR` in every context.

## Dependency Ordering: Address, Data, and Control

ARMv8 preserves certain dependencies that x86 programmers often take for granted. The most important is the address dependency. If you load a pointer with a relaxed load, and then dereference that pointer, the load of the pointed-to data cannot be reordered before the pointer load. This is true even without an acquire operation. The hardware tracks the dependency and ensures that the second load does not issue until the first load has produced its value. This is the foundation of read-copy-update (RCU) and many lock-free data structures that use `memory_order_consume` or relaxed loads with explicit dependencies.

A data dependency is similar. If you load a value and then use that value to compute an address or another value that is later loaded, the dependent load is ordered after the first load. The hardware respects the data flow. This is why you can often avoid acquire fences when traversing a linked list if the traversal is driven by pointers loaded from the list itself. The dependency chain provides the ordering.

Control dependencies are different. If you load a value, branch on it, and then perform a memory access in the taken path, ARMv8 does not guarantee that the access is ordered after the load. The hardware may speculate the branch and execute the access before the load completes. This is a common source of bugs when porting code from x86, where TSO preserves load-load ordering and control dependencies often appear to work. On ARMv8, a control dependency does not order memory accesses. You need an acquire load or a fence.

Consider this pattern:

```
// Thread 0
flag = 1;          // plain store

// Thread 1
if (flag) {        // plain load
  data = 1;        // plain store
}
```

On ARMv8, Thread 1 may speculate that `flag` is nonzero, execute `data = 1`, and only later discover that `flag` was actually zero. If the speculation is wrong, the store to `data` is squashed. But if another thread observes `data == 1` before `flag == 1`, the behavior is still allowed by the architecture. The control dependency does not prevent the reordering. To make this pattern safe, Thread 0 must use a release store for `flag`, and Thread 1 must use an acquire load for `flag`. The acquire load creates a barrier that prevents subsequent stores from being reordered before it, even under speculation.

Address and data dependencies are not a substitute for acquire/release when you need to order independent accesses. They only order the specific accesses that are part of the dependency chain. If you load a pointer, dereference it, and then store to an unrelated global, the store is not ordered by the pointer dependency. You need an acquire or a release depending on the direction. This is why modern C++ code should use `memory_order_acquire` and `memory_order_release` explicitly rather than relying on dependencies. The compiler may optimize away dependencies if you are not careful, and the hardware only guarantees the dependency ordering for the actual dependent operations.

## Microarchitectural Cost of Ordering on ARMv8

The cost of an acquire load or a release store is not a fixed number of cycles. It depends on the microarchitecture, the cache state, and the surrounding code. On a modern ARM core, an `LDAR` or `LDAPR` is usually implemented as a normal load with an additional ordering constraint. The load can still hit in the L1 cache and return in a few cycles. The constraint prevents subsequent memory accesses from issuing before the acquire load completes. In a single-threaded workload, this constraint is invisible. In a multi-threaded workload, it may cause the load/store unit to stall if there are dependent accesses in flight.

A `STLR` is often implemented by placing the store in a separate buffer or by marking it as a release store. The core must ensure that all prior stores are visible before the release store becomes visible. This can be done by waiting for the store buffer to drain up to the release store, or by using a mechanism that preserves order in the coherence protocol. On a contended cache line, the release store may trigger a cache-line transfer, and the ordering constraint may delay the transfer until prior stores are acknowledged. The dominant cost is usually the cache coherence traffic, not the ordering instruction itself.

`DMB` is more expensive than acquire/release because it is a full barrier. It orders all memory accesses before it with respect to all memory accesses after it. The hardware may need to drain the store buffer, wait for outstanding loads to complete, and prevent new accesses from issuing until the barrier is satisfied. On some cores, a `DMB SY` can cost tens of cycles even when the caches are warm. `DSB` is even stronger and waits for all explicit memory accesses to complete, which can be hundreds of cycles. `ISB` flushes the pipeline and is used for instruction synchronization, not data ordering, but it can be expensive because it discards speculative work.

The specialized barriers `DMB ST` and `DMB LD` are cheaper because they only order stores with stores or loads with loads. They are useful when you need a specific ordering that does not fit the acquire/release pattern. For example, `DMB ST` can be used to order two relaxed stores without forcing a full barrier. But even these specialized barriers can be more expensive than a release store followed by an acquire load, because they may drain buffers that acquire/release instructions can bypass.

ARMv8.3 `LDAPR` is often cheaper than `LDAR` because it relaxes the ordering between acquire and release operations. On some implementations, `LDAR` requires a stronger pipeline interlock that prevents the core from issuing later stores until the acquire load has completed. `LDAPR` only orders later accesses after the acquire load, without the additional RCsc constraints. The difference is small in absolute terms, but it can matter in tight loops where every cycle counts. Compilers will use `LDAPR` for C++ acquire loads when targeting ARMv8.3+ and when they can prove that the weaker semantics are sufficient. If you are writing assembly or using inline asm, you should choose the instruction that matches your actual ordering requirements.

## Testing Memory Ordering Assumptions on Real Hardware

You cannot fully validate a weak-memory algorithm by running it on x86 and assuming it will work on ARMv8. You need to test on real ARM hardware, and you need to test the specific reorderings that the architecture allows. The most practical tool for this is the `litmus7` harness from the herdtools7 suite. It takes small concurrent programs written in a `.litmus` format, compiles them for the target architecture, and runs them many times while observing the possible outcomes. It can also generate assembly and run under different conditions.

A litmus test is a small program with a fixed number of threads and a set of allowed outcomes. For example, the SB+rel+acq test described earlier can be written as a litmus test and run on an ARMv8 machine. If the machine implements RCsc, the outcome `0,0` will never appear. If you replace `LDAR` with `LDAPR`, the outcome `0,0` may appear. Running the test thousands or millions of times gives you empirical evidence about the hardware's behavior. It is not a proof, because the hardware may not exhibit the reordering in a given run, but it can catch bugs and confirm that your mental model matches reality.

`herd7` is a companion tool that simulates litmus tests against a formal model of the architecture. It can exhaustively explore all allowed outcomes for a small test and tell you whether a particular outcome is permitted. This is invaluable for understanding subtle cases. You can write a litmus test, run it through `herd7`, and see exactly which reorderings the model allows. Then you can run `litmus7` on real hardware to see if the hardware actually exhibits them. The combination of formal modeling and empirical testing is much stronger than either alone.

When testing your own code, you should focus on the specific patterns that are known to be weak on ARMv8. Publication patterns, reference counting, seqlocks, and lock-free queues are all candidates. You can instrument your code with assertions that check for impossible outcomes, or you can extract the core synchronization pattern into a litmus test and run it separately. Stress testing with many threads and varying timing can also help, but it is less reliable than a targeted litmus test because the reordering may be rare.

Finally, remember that different ARM cores implement the architecture differently. A reordering that never happens on one core may happen on another. Apple silicon, Graviton, and Cortex-A cores all implement the ARMv8 memory model, but their microarchitectures may make some reorderings more or less likely. If your code must be portable across ARMv8 implementations, you should assume the weakest behavior allowed by the architecture and use acquire/release operations accordingly. Testing on multiple cores is the only way to gain confidence that your code is correct everywhere.

## Acquire/Release in the Linux Kernel on ARMv8

The Linux kernel has its own memory-ordering API that predates C11 atomics and is designed to map efficiently to each architecture. On ARMv8, primitives such as `smp_load_acquire()`, `smp_store_release()`, `smp_mb()`, `smp_rmb()`, and `smp_wmb()` are the standard tools. They are not identical to C++ atomics. They operate on normal kernel memory and rely on the kernel's assumptions about data races. The kernel generally forbids data races on ordinary variables, but it allows certain patterns where the programmer uses barriers to order accesses to variables that are not declared atomic in the C sense.

On ARMv8, `smp_store_release()` typically compiles to `STLR`, and `smp_load_acquire()` compiles to `LDAR` or `LDAPR` depending on the kernel configuration and the target revision. The kernel has to support ARMv8.0 and later, so it cannot unconditionally use `LDAPR`. It uses runtime patching or compile-time alternatives to select the best instruction for the CPU. This is a common pattern in architecture-specific code: the kernel wants the cheapest ordering that is correct for the detected hardware. If the CPU supports ARMv8.3, `LDAPR` can be used for acquire loads that do not require RCsc. If not, `LDAR` is used.

The kernel also provides `smp_mb__after_atomic()` and similar helpers for cases where an atomic operation on a weakly ordered architecture does not imply a full barrier. On x86, many atomic operations are already full barriers, so these helpers are no-ops. On ARMv8, they may emit a `DMB`. This is a classic portability trap: code that works on x86 because an atomic read-modify-write happens to order everything may fail on ARMv8 because the atomic operation only orders itself. The kernel's documentation is explicit about which primitives provide which ordering, but the details are easy to forget.

One important kernel pattern is the read-copy-update (RCU) publication. A writer initializes a structure, then publishes a pointer with `rcu_assign_pointer()`. On ARMv8, this includes a release barrier so that the initialization stores are visible before the pointer store. A reader uses `rcu_dereference()` to load the pointer with a dependency or acquire semantics. The dependency ordering ensures that the fields of the structure are not read before the pointer. The kernel relies on address dependencies for this, but it also has to prevent the compiler from breaking the dependency. The `READ_ONCE()` and `WRITE_ONCE()` macros are used to prevent compiler reordering and tearing. They do not provide hardware ordering by themselves; they are paired with barriers or acquire/release operations.

Seqlocks are another area where ARMv8 requires care. A seqlock writer increments a sequence counter, writes data, then increments the counter again. Readers check the counter before and after reading. The writer must use release semantics when updating the counter after the data, and the reader must use acquire semantics when reading the counter. On ARMv8, a plain store to the sequence counter followed by a plain store to the data can be observed out of order. The kernel's seqlock implementation uses `smp_wmb()` or release stores to prevent this. If you are porting a seqlock from x86, where store-store ordering is preserved, you may need to add explicit barriers on ARMv8.

## C++ Atomics and Compiler Instruction Selection

When you write portable C++ with `std::atomic`, you are not writing ARMv8 assembly directly. The compiler translates your memory order arguments into instructions and compiler barriers. Understanding that translation is essential if you want to reason about performance and correctness. A `load(std::memory_order_acquire)` on ARMv8 will usually produce an `LDAR` or `LDAPR`. A `store(std::memory_order_release)` will usually produce an `STLR`. A `load(std::memory_order_relaxed)` will produce a plain load, but the compiler may still reorder it with other operations unless you use `volatile` or other constraints.

The compiler is allowed to optimize atomics according to the C++ memory model. It can merge, eliminate, or reorder operations as long as the observable behavior is consistent with the model. On ARMv8, this means the compiler can use weaker instructions when it can prove that the stronger ordering is not needed. For example, if you have an acquire load whose result is only used in a way that does not require ordering, the compiler might still emit `LDAR` because the source says acquire. It cannot drop the acquire semantics entirely. But it can choose `LDAPR` if the target supports it and if the C++ model permits. In practice, compilers are conservative because proving that RCpc is sufficient is hard. They often emit `LDAR` for acquire loads unless you explicitly target ARMv8.3 and use a flag such as `-march=armv8.3-a`.

There is also the question of compiler barriers. A compiler barrier prevents the compiler from moving memory accesses across a point in the code, but it does not emit a hardware instruction. On ARMv8, you often need both. For example, `asm volatile("" ::: "memory")` is a compiler barrier. It tells the compiler not to reorder memory operations across the asm statement, but it does not tell the CPU to order anything. If you need hardware ordering, you must use an acquire/release instruction or a `DMB`. This distinction is a common source of bugs in code that was written for x86, where the compiler barrier was often sufficient because the hardware already provided the ordering.

The `memory_order_consume` order is another subtle case. C++20 deprecated it in favor of `memory_order_acquire` because compilers had trouble implementing it correctly. On ARMv8, consume semantics map naturally to dependency ordering. A relaxed load followed by a dependent access can be ordered without an acquire instruction. But the compiler must preserve the dependency through optimization. If it replaces the pointer with a constant or breaks the dependency chain, the hardware ordering is lost. This is why many projects use acquire instead of consume, even though acquire may be slightly more expensive. The performance difference is usually small, and the correctness benefits are large.

When writing inline assembly for ARMv8, you must be careful to specify the correct memory clobber and to use the right instruction. An `LDAR` has acquire semantics, but it also has RCsc semantics. If you only need RCpc, use `LDAPR` on ARMv8.3+. If you need a full barrier, use `DMB ISH` or `DMB SY` depending on the shareability domain. The shareability domain matters: `ISH` covers the inner shareable domain, which includes all cores in the same cluster or coherency domain. `SY` covers the full system. Using `DMB SY` when `DMB ISH` would suffice can be unnecessarily expensive. The kernel and most user-space code use inner shareable barriers because that is the domain that matters for thread synchronization.

## Lock-Free Patterns Under RCpc

RCpc changes the cost model for lock-free data structures, but it does not change the fundamental patterns. A lock-free queue that uses release stores to publish nodes and acquire loads to consume them will work with either RCsc or RCpc. The difference appears in algorithms that use acquire and release as bidirectional fences. For example, a simple spinlock can be implemented with an acquire load in the spin loop and a release store to unlock. That pattern is correct under RCpc. The release store orders the critical section's stores before the unlock, and the acquire load orders the lock's subsequent loads after the lock acquisition. There is no need for RCsc.

A more complex pattern is the sequence lock, or seqlock. A writer does `seq++` (relaxed or release), writes data, then `seq++` (release). A reader does `seq1 = seq.load(acquire)`, reads data, then `seq2 = seq.load(acquire)`, and retries if `seq1 != seq2` or if `seq1` is odd. Under RCpc, the acquire loads order the data reads after the sequence reads. The release stores order the data writes before the sequence updates. The reader's two acquire loads do not need to be ordered with each other beyond program order, and the writer's two release stores do not need to be ordered with each other beyond program order. RCpc is sufficient. The seqlock works on ARMv8 with `LDAPR` and `STLR`.

Reference counting is another common pattern. A thread increments a reference count with a relaxed read-modify-write, then uses an acquire fence or acquire load before accessing the object. When the count drops to zero, a release store or release fence ensures that all prior accesses are visible before the object is freed. This pattern works under RCpc. The acquire fence orders subsequent accesses after the increment, and the release fence orders prior accesses before the decrement. There is no need for the stronger RCsc ordering between the acquire and release operations.

Where RCpc can be insufficient is in algorithms that rely on the total order of acquire and release operations. For example, some algorithms use a pair of acquire loads and release stores to implement a lightweight barrier that is stronger than a single acquire or release. The SB+rel+acq litmus test is the canonical example. If your algorithm assumes that two threads cannot both read the old value in that test, you need RCsc or an explicit `DMB`. This is rare in standard lock-free data structures, but it can appear in custom synchronization primitives, transactional memory, and some forms of optimistic concurrency control.

The practical advice is to start with the C++ memory model as your specification. If your algorithm is correct under the C++ memory model with acquire/release, it is correct under RCpc. If you find yourself relying on properties that are not guaranteed by C++ acquire/release, you are probably relying on RCsc or on x86 TSO. In that case, you should either add explicit fences or redesign the algorithm to use standard acquire/release. The performance cost of using `LDAR` instead of `LDAPR` is usually small compared to the cost of a subtle correctness bug.

## DMA, Device Drivers, and Non-Coherent Agents

Memory ordering on ARMv8 is not only about CPU cores. Device drivers and DMA engines introduce another set of ordering requirements. A DMA-capable device may not be coherent with the CPU caches, or it may be coherent but still have its own ordering rules. The ARMv8 architecture defines shareability domains and memory attributes that determine how accesses from different agents are ordered. When a driver writes a descriptor to memory and then rings a doorbell, it must ensure that the descriptor is visible to the device before the doorbell write. On ARMv8, this usually requires a `DMB` or a release store, depending on the device and the interconnect.

The Linux kernel provides `dma_wmb()` and `dma_rmb()` for this purpose. These are weaker than `smp_wmb()` and `smp_rmb()` because they only need to order accesses between the CPU and the device, not between CPUs. On ARMv8, `dma_wmb()` may compile to `DMB OSHST` or a similar barrier that covers the outer shareable domain. The exact instruction depends on the architecture and the device's coherency attributes. Using `smp_wmb()` instead of `dma_wmb()` is not incorrect, but it may be more expensive than necessary. Using a plain store is incorrect because the device may observe the doorbell before the descriptor.

Non-coherent DMA adds another layer. The CPU may need to clean the data cache to the point of coherency before the device can read the descriptor. This is done with cache maintenance instructions such as `DC CVAC` or `DC CVAP`. The ordering between the cache maintenance and the doorbell write is critical. A `DSB` is often used to ensure that the cache maintenance has completed before the doorbell is rung. `DSB` is stronger than `DMB` because it waits for the maintenance operation to finish, not just orders it. This is a case where acquire/release instructions are not sufficient because they do not interact with cache maintenance operations.

Device drivers also have to deal with read ordering. When a device writes data to memory and then updates a status flag, the CPU must read the status flag before reading the data. On ARMv8, a plain load of the status flag followed by a plain load of the data can be reordered. The driver must use an acquire load or a `DMB` to ensure that the data load happens after the status load. This is the same message-passing pattern as CPU-to-CPU communication, but with a device as the writer. The ARMv8 memory model applies to all agents in the shareable domain, so the same rules apply.

The complexity of device ordering is one reason why ARMv8 systems code is often more verbose than x86 code. On x86, the strong TSO model and the coherent interconnect hide many of these issues. On ARMv8, the driver author must be explicit about every ordering requirement. This is not a flaw in ARMv8; it is a consequence of a weaker model that allows more aggressive optimization. The cost is paid in software complexity, but the benefit is a memory system that can scale to many cores and devices without the overhead of a global ordering point.

## Atomic Read-Modify-Write and the LSE Extension

ARMv8.0 provides atomic read-modify-write through load-exclusive/store-exclusive pairs. A typical atomic increment is:

```
loop:
  LDXR w0, [x1]
  ADD w0, w0, #1
  STXR w2, w0, [x1]
  CBNZ w2, loop
```

The `LDXR`/`STXR` pair creates a global exclusive monitor. If another core writes to the same address between the load and the store, the store fails and the loop retries. This is atomic, but it is not ordered. A relaxed `LDXR`/`STXR` loop can be reordered with surrounding memory accesses. If you need acquire or release semantics, you must add a `DMB` or use an acquire/release variant. On ARMv8.0, a common pattern is to use `LDXR`/`STXR` for the atomic operation and then a `DMB ISH` before or after, depending on the required ordering. This is expensive under contention because the exclusive monitor can be lost frequently, causing the loop to spin.

ARMv8.1 introduced the Large System Extensions (LSE), which add single-instruction atomic operations. These include `LDADD` (atomic add), `LDCLR` (atomic clear bits), `LDEOR` (atomic exclusive OR), `LDSET` (atomic set bits), `SWP` (atomic swap), and `CAS` (compare and swap). Each has variants with acquire (`A`), release (`L`), or both (`AL`) semantics. For example, `LDADDAL` is an atomic add with acquire-release semantics. `LDADD` without a suffix is relaxed. The LSE instructions are atomic but not ordered by default. A relaxed `LDADD` can be reordered with surrounding accesses. If you need ordering, you must use `LDADDAL` or pair the relaxed operation with a barrier.

The C++ memory model maps naturally onto these instructions. `fetch_add(std::memory_order_relaxed)` maps to `LDADD`. `fetch_add(std::memory_order_acq_rel)` maps to `LDADDAL`. `compare_exchange_strong` with `memory_order_acq_rel` on success maps to `CASAL`. On ARMv8.0, the compiler must synthesize the operation from `LDXR`/`STXR` and insert appropriate barriers. This is one reason why ARMv8.1+ hardware can be significantly faster for contended atomic counters and reference counts. The LSE instructions avoid the retry loop and can be handled directly by the cache coherence protocol.

The ordering of a read-modify-write operation is subtle. A relaxed RMW is atomic with respect to other accesses to the same address, but it does not order accesses to other addresses. For example, if you do a relaxed `fetch_add` on a reference count and then read a pointer, the read can be reordered before the increment. If you need the increment to act as an acquire operation, you must use `fetch_add(memory_order_acquire)` or a separate acquire fence. Similarly, a release RMW orders prior accesses before the RMW, but does not order subsequent accesses. An acquire-release RMW orders both directions. This is exactly the C++ semantics, and it is important to remember that atomicity and ordering are separate properties.

The `CAS` instruction deserves special attention. On ARMv8, `CAS` has acquire, release, and acquire-release variants. The acquire/release semantics apply to the successful case. On failure, the operation is a load, and the ordering is limited to what the instruction provides. C++ `compare_exchange_weak` and `compare_exchange_strong` take separate success and failure memory orders. The failure order cannot be `memory_order_release` or `memory_order_acq_rel`. On ARMv8, the compiler will use a `CAS` variant that provides the required ordering for success and a load with the required ordering for failure. If you specify `memory_order_acq_rel` for success and `memory_order_acquire` for failure, the compiler may use `CASAL` and rely on the acquire part for the failure path. This is efficient, but it requires the hardware to support the combined semantics. On ARMv8.0, the compiler may need a `DMB` in the failure path, which can be costly in a spin loop.

## The Axiomatic Relations: po, rf, co, fr, and Friends

The ARMv8 memory model is defined as a set of relations over memory events. Understanding these relations is not necessary for everyday programming, but it helps when reading the architecture specification or using formal tools. The main relations are:

- `po`: program order. This is the order of instructions in a single thread.
- `rf`: reads-from. A read event is related to the write event that produced its value.
- `co`: coherence order. For each address, the writes to that address are totally ordered. This is the order in which the writes become visible to all observers.
- `fr`: from-read. A read event is related to writes that come after the write it read from in the coherence order.
- `dob`: dependency-ordered-before. This includes address dependencies and data dependencies.
- `bob`: barrier-ordered-before. This is created by `DMB`, `DSB`, and acquire/release instructions.
- `ob`: ordered-before. This is the union of several relations, including `po`, `rf`, `fr`, `co`, `dob`, and `bob`, with certain restrictions.

The model then defines which executions are allowed. An execution is allowed if there is a coherence order and a reads-from relation that satisfy the axioms. The key axiom is that `ob` must be acyclic. If the relations form a cycle, the execution is forbidden. This is how litmus tests are evaluated. For example, in the message-passing test, the forbidden outcome would require a cycle involving `po`, `rf`, `fr`, and `co`. The release store and acquire load add `bob` edges that break the cycle.

The ARMv8 model is other-multi-copy atomic (OMA). This means that a write becomes visible to all other observers at the same time, but the writing thread may observe its own write earlier. This is weaker than multi-copy atomicity, where the write becomes visible to everyone, including the writer, at the same instant. OMA is strong enough to make some reasoning easier, but it still allows the weak behaviors we have discussed. The model also has a notion of `externally observable` events, which are the events that can be observed by other threads. Internal microarchitectural reorderings that do not affect the observable order are not modeled.

For practical purposes, you do not need to memorize these relations. But if you use `herd7` to test a litmus test, the tool will show you the relations and the cycle that makes an outcome forbidden. This can be a powerful debugging aid when you are trying to understand why a particular pattern is or is not allowed on ARMv8.

## Interrupts, Exceptions, and Ordering

Memory ordering on ARMv8 applies across exceptions and interrupts. When an interrupt is taken, the processor saves the current context and jumps to a handler. The handler may access shared memory that the interrupted thread also accesses. The architecture does not automatically order memory accesses before the interrupt with accesses in the handler. If the handler communicates with the interrupted thread, you must use acquire/release operations or barriers.

Consider a device driver where the interrupt handler writes a status flag and the interrupted thread reads it. The handler must use a release store for the flag so that any prior data writes are visible before the flag. The thread must use an acquire load for the flag so that subsequent data reads are ordered after the flag. If the handler uses a plain store and the thread uses a plain load, the thread may see the flag set but read stale data. This is the same message-passing pattern as CPU-to-CPU communication, but with an exception boundary in between.

Exceptions also interact with system register updates. When you change a system register that affects translation or instruction fetch, such as `TTBR0_EL1`, `SCTLR_EL1`, or `VBAR_EL1`, you need a `DSB` followed by an `ISB`. The `DSB` ensures that the write to the system register has completed and is visible to the relevant parts of the pipeline. The `ISB` flushes the pipeline and ensures that subsequent instructions are fetched using the new configuration. Without the `ISB`, the processor may continue to execute instructions using the old translation or exception vector. This is a common source of bugs in boot code and hypervisors.

Interrupt masking does not provide memory ordering. Disabling interrupts prevents the handler from running, but it does not prevent the hardware from reordering memory accesses. If you need to communicate with a handler that may run after interrupts are re-enabled, you still need release semantics on the writer side and acquire semantics on the reader side. The same applies to signal handlers in user space, although the C and C++ standards have their own rules about what is safe to do in a signal handler. On ARMv8, the hardware ordering requirements are in addition to the language-level rules.

## Virtualization and Stage-2 Translation

Hypervisors on ARMv8 manage stage-2 translation tables that map guest physical addresses to host physical addresses. Updating a stage-2 mapping is a delicate operation because the guest may be running on another core and using the old mapping. The sequence is roughly:

1. Write the new stage-2 page table entry.
2. Execute a `DSB ISHST` to ensure the write is visible to the translation walkers.
3. Execute a `TLBI` instruction to invalidate stale TLB entries for the affected virtual address or ASID.
4. Execute a `DSB ISH` to wait for the `TLBI` to complete.
5. Execute an `ISB` to synchronize the instruction stream.

The `DSB ISHST` is a store barrier that ensures the page table write is visible before the `TLBI`. Without it, the `TLBI` could execute before the new entry is visible, and the translation walker might read the old entry. The `DSB ISH` after the `TLBI` ensures that the invalidation has completed on all cores in the inner shareable domain before the hypervisor continues. The `ISB` ensures that subsequent instructions are fetched with the new translation context. This sequence is specified by the ARM architecture and is not optional.

Stage-2 faults and MMIO accesses also have ordering implications. When a guest accesses an MMIO region, the hypervisor may trap the access and emulate it. The ordering of the emulated access must be consistent with the guest's memory model. If the guest expects a release store to order prior accesses, the hypervisor must preserve that ordering when emulating the store. This is one reason why MMIO emulation in hypervisors is complex. The hypervisor must not only emulate the device but also respect the memory ordering semantics of the guest architecture.

## Porting Checklist from x86 TSO to ARMv8

If you are porting a lock-free algorithm from x86-64 to ARMv8, use this checklist:

- Replace plain flag stores with release stores. On x86, a plain store is often sufficient for publication because TSO preserves store-store order. On ARMv8, it is not.
- Replace plain flag loads with acquire loads. On x86, a plain load is often sufficient because TSO preserves load-load order. On ARMv8, it is not.
- Do not rely on store-store ordering. Two independent plain stores can be observed out of order.
- Do not rely on load-load ordering. Two independent plain loads can be observed out of order.
- Do not rely on control dependencies. A branch on a loaded value does not order subsequent memory accesses.
- Use `std::atomic` with explicit memory orders. Avoid `volatile` for synchronization; it does not provide hardware ordering.
- Audit seqlocks, RCU, reference counting, and hazard pointers. These patterns often rely on acquire/release or fences.
- In the Linux kernel, use `smp_load_acquire()`, `smp_store_release()`, `smp_mb()`, `smp_rmb()`, and `smp_wmb()` instead of plain accesses.
- Test on real ARM hardware with litmus tests. Do not assume that passing on x86 implies correctness on ARMv8.
- Consider `LDAPR` only if you understand RCpc and have verified that your algorithm does not require RCsc.
- Use `DMB` only when acquire/release is insufficient. Prefer acquire/release instructions because they are more precise and often cheaper.
- Measure the cost of ordering in your specific workload. The overhead may be negligible or significant depending on contention.

## Case Study: Lock-Free MPMC Queue with Acquire/Release

A classic lock-free bounded MPMC queue uses a sequence number per slot. The enqueue operation is:

```
pos = tail.fetch_add(1, std::memory_order_relaxed);
slot = &buffer[pos % N];
while (slot->seq.load(std::memory_order_acquire) != pos) {
  // wait or spin
}
slot->data = value;
slot->seq.store(pos + 1, std::memory_order_release);
```

The dequeue operation is:

```
pos = head.fetch_add(1, std::memory_order_relaxed);
slot = &buffer[pos % N];
while (slot->seq.load(std::memory_order_acquire) != pos + 1) {
  // wait or spin
}
value = slot->data;
slot->seq.store(pos + N, std::memory_order_release);
```

This queue uses relaxed `fetch_add` on the head and tail indices. The ordering is provided by the acquire load and release store on the sequence number. The release store on `seq` ensures that the data write is visible before the sequence number is updated. The acquire load on `seq` ensures that the data read happens after the sequence number is observed. This is sufficient under both RCsc and RCpc. On ARMv8.3+, the acquire load can be `LDAPR`, and the release store is `STLR`. The relaxed `fetch_add` can be `LDADD`. This is a good example of how acquire/release can be used without full barriers.

If you were to replace the acquire load with a relaxed load, the queue would be broken on ARMv8. The reader could observe the sequence number update before the data write, and read stale data. If you were to replace the release store with a relaxed store, the writer could update the sequence number before the data write is visible. The acquire/release pair is essential. The relaxed `fetch_add` on the head and tail is safe because the sequence number provides the necessary ordering for the data. The head and tail indices themselves are only used to compute the slot address, and the sequence number check ensures that the slot is ready.

## Measuring the Cost: Microbenchmarks and What to Look For

To measure the cost of ordering on ARMv8, you need to isolate the ordering operation from other effects. A simple microbenchmark can compare a plain load, an acquire load, a relaxed store, and a release store in a single-threaded loop. In a single-threaded context, the ordering instructions are nearly free because there is no other core to observe reorderings. The cost becomes visible when multiple cores contend on the same cache line.

Use `perf stat` to count cycles, instructions, and cache misses. Use `perf c2c` to detect false sharing and cache-line contention. Use `CNTVCT_EL0` or `clock_gettime` to measure elapsed time. Be aware that the act of measuring can perturb the system. Pin threads to specific cores to reduce migration. Warm up the caches before measuring. Run the benchmark many times and report the distribution, not just the average.

Typical numbers on a modern ARMv8 core are approximate and vary widely. An uncontended acquire load may cost a few cycles more than a plain load. A release store may cost a few cycles more than a plain store. A `DMB ISH` may cost tens of cycles. A `DSB` may cost hundreds. A contended release store that causes a cache-line transfer may cost hundreds of cycles, dominated by coherence traffic. LSE atomics are often faster than LL/SC loops under contention because they avoid the retry loop and can be handled by the cache coherence protocol. However, LSE atomics still require a cache-line transfer if the line is not in the appropriate state.

The most important measurement is the end-to-end performance of your actual workload. A microbenchmark can tell you the cost of a single operation, but it cannot tell you how that cost interacts with the rest of your system. Use profiling to identify hot spots. If a lock-free queue is a bottleneck, measure the throughput and latency under different levels of contention. Try replacing `LDAR` with `LDAPR` if you are on ARMv8.3+ and see if it makes a difference. Try using `DMB` instead of acquire/release and see how much it costs. The results will depend on your specific hardware and workload.

Correctness comes before performance. A faster but incorrect algorithm is worthless. Use litmus tests and formal tools to validate your memory ordering assumptions, and only then optimize the ordering operations. The cost of weak consistency is real, but it is manageable with disciplined use of acquire/release and a clear understanding of the ARMv8 memory model.
