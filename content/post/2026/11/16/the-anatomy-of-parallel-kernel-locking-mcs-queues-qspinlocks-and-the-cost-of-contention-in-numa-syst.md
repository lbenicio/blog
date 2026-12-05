---
title: "The Anatomy of Parallel Kernel Locking: MCS Queues, qspinlocks, and the Cost of Contention in NUMA Systems"
description: "A systems-level examination of kernel spinlock design, from test-and-set to MCS queues, qspinlocks, paravirtualized locks, and NUMA-aware contention."
date: "2026-11-16"
author: "Leonardo Benicio"
tags: ["parallel computing","operating systems","kernel","locking","NUMA","concurrency"]
categories: ["Systems Design","Parallel Computing"]
draft: false
cover: "https://cdn.lbenicio.dev/static/images/blog/the-anatomy-of-parallel-kernel-locking-mcs-queues-qspinlocks-and-the-cost-of-contention-in-numa-syst-2026-11-16.jpg"
coverAlt: "A stylized multicore processor diagram with glowing cache-line paths, a central lock node, and queues of waiting cores arranged near local caches to illustrate NUMA-aware kernel locking."
---

# The Anatomy of Parallel Kernel Locking: MCS Queues, qspinlocks, and the Cost of Contention in NUMA Systems

Kernel locks are often treated as a binary choice: either you take a spinlock or you do not. That framing hides the actual engineering problem. A spinlock is not one primitive. It is a family of protocols for deciding who may enter a critical section, how waiters learn that the section is free, and how much cache-coherence traffic the decision generates. On a single-core machine, almost any correct spinlock is fast enough. On a modern multicore NUMA server, the difference between a naive test-and-set lock and a queue-based lock can be the difference between a scalable kernel subsystem and a machine that spends most of its cycles bouncing cache lines between sockets.

This article examines the anatomy of parallel kernel locking, with a focus on MCS queues, Linux qspinlocks, and the way NUMA topology changes the cost model. The goal is not to survey every lock in the kernel. It is to build a precise mental model of why queue-based locks exist, what they actually optimize, and where they still pay unavoidable costs.

## Why spinlocks remain central in kernel code

User-space programs can often avoid spinlocks. They can block, park a thread, or hand work to a scheduler. Kernel code has fewer options. Interrupt handlers, scheduler internals, memory-management paths, and low-level device drivers frequently run in contexts where sleeping is illegal or prohibitively expensive. A spinlock is the natural primitive when the critical section is short and the lock holder is expected to make progress on another CPU.

The correctness requirements are severe. A kernel spinlock must work under preemption, interrupts, NMIs, and virtualization. It must not deadlock if an interrupt arrives while the lock is held. It must interact correctly with memory ordering on weakly ordered architectures. It must also avoid pathological behavior when hundreds of CPUs contend for the same word.

That last requirement is where the interesting design work happens. The atomic instruction itself, such as `lock cmpxchg` on x86 or `ldaxr/stlxr` on ARM, is only one part of the cost. The larger cost is usually cache coherence. A lock word is a shared cache line. Every atomic read-modify-write to that line requires exclusive ownership. When many CPUs poll or attempt to acquire the same lock, the line migrates between cores and sockets. The lock becomes a serialization point not just logically, but physically.

## The naive spinlock and cache-line ping-pong

The simplest spinlock is a single integer with two states: unlocked and locked. Acquisition is an atomic test-and-set or compare-and-exchange loop. Release is a store.

```c
while (atomic_exchange(&lock, 1) == 1) {
    /* spin */
}
```

This is correct in a basic sense, but it scales poorly. Every waiter repeatedly executes an atomic read-modify-write on the same cache line. Atomic operations require exclusive ownership, so each attempt invalidates the line in every other cache. The line ping-pongs between CPUs. On a two-socket system, many of those transfers cross the interconnect.

The naive lock is also unfair. There is no queue. When the lock is released, any waiter can win. A CPU that is already spinning aggressively may repeatedly beat a CPU that was delayed by an interrupt or a cache miss. Under heavy contention, some waiters can starve for long periods.

A slightly better variant spins on a read before attempting the atomic operation. That reduces the number of atomic writes, because waiters can share the cache line in a read-only state until it changes. But the release still invalidates all readers, and the next acquisition still requires an exclusive transfer. The improvement is real, but it does not change the fundamental bottleneck.

## Ticket locks: fairness without local spinning

A ticket lock introduces FIFO ordering. It uses two counters: `next_ticket` and `now_serving`. A CPU acquires a ticket with an atomic fetch-and-increment. It then spins until `now_serving` equals its ticket. Release increments `now_serving`.

```c
unsigned my_ticket = atomic_fetch_add(&next_ticket, 1);
while (atomic_load(&now_serving) != my_ticket) {
    /* spin */
}
```

Ticket locks solve the fairness problem. Waiters are served in the order they arrived. They also avoid atomic writes in the spin loop: waiters read `now_serving`, so the cache line can be shared among them. The release writes to `now_serving`, invalidating those readers, and the next waiter observes the new value.

But ticket locks still have a scalability problem. All waiters poll the same `now_serving` cache line. On a large NUMA machine, that line may be remote for most CPUs. The release invalidates every cached copy across the system. The coherence traffic is lower than a test-and-set lock, but it is still global. There is no local spinning. Every waiter is coupled to the same cache line.

Ticket locks are a useful baseline because they isolate the next design goal: keep FIFO ordering, but make waiters spin on memory that is local to them.

## MCS locks: per-CPU queue nodes and local spinning

The MCS lock, named after Mellor-Crummey and Scott, is a queue-based spinlock. Instead of a single shared counter, each waiter has its own node, typically allocated on its own stack or per-CPU area. The lock maintains a tail pointer. A waiter swaps its node into the tail and links itself behind the previous tail. It then spins on a `locked` flag inside its own node.

The core algorithm is compact. On acquisition, a CPU performs an atomic exchange on the tail pointer. If the old tail was null, the lock was free, and the CPU owns it. Otherwise, the CPU sets the old tail's `next` pointer to its own node and spins on its own `locked` flag. On release, if there is no next node, the CPU tries to reset the tail to null with a compare-and-exchange. If that fails, another CPU is in the middle of enqueueing, so the releaser waits for `next` to appear and then hands the lock to that node. If there is a next node, the releaser sets that node's `locked` flag to true.

The important property is local spinning. Each waiter polls its own node's `locked` flag. That node is usually in the waiter's local cache. The release writes to the next waiter's node, transferring ownership directly. Waiters do not all poll a single global cache line.

MCS locks are FIFO and fair. They also reduce coherence traffic dramatically under high contention. But they are not free. Acquisition still requires an atomic exchange on the global tail pointer. That tail pointer is a shared cache line, so every enqueue causes a coherence transfer. Release may require a compare-and-exchange or a remote read of the next node. On NUMA systems, the previous tail and next node may be remote. The queue node itself is local, but the links between nodes can cross sockets.

Memory ordering is also delicate. The node must be fully initialized before it is published through the tail pointer. The handoff via `locked` must have release semantics on the unlock side and acquire semantics on the lock side. On x86, these are often implicit, but on ARM and RISC-V they must be explicit. A correct MCS implementation is a small exercise in publish-subscribe memory ordering.

## qspinlocks: MCS ideas in a 32-bit word

Linux's qspinlock is a hybrid design that brings MCS-style queueing into a compact lock word. The classic qspinlock uses a 32-bit word. It encodes a locked byte, a pending byte, and a tail index. The tail index identifies a per-CPU MCS node. The fast path is a simple compare-and-exchange from zero to locked. If the lock is uncontended, that is the entire cost.

The slow path is more involved. When the fast path fails, the CPU encodes itself into the tail and exchanges the lock word. If the previous tail was zero, the CPU has acquired the lock. Otherwise, it links its per-CPU node behind the previous tail and spins on its local node's `locked` flag. This preserves the MCS property that waiters spin locally.

The pending bit is an optimization for the transition between uncontended and contended states. It allows a waiter to spin on the lock word itself and claim the lock when it is released, rather than immediately enqueueing. This reduces queue operations in lightly contended cases. Under heavy contention, the queue still forms, and local spinning takes over.

qspinlocks are not a single algorithm across all architectures. Linux has paravirtualized variants for virtual machines. In a VM, a vCPU that is preempted while holding a spinlock can stall the entire guest. Paravirtualized qspinlocks can halt the vCPU or yield to the hypervisor instead of spinning, reducing wasted CPU time. The exact behavior depends on the hypervisor and the configuration.

The qspinlock design illustrates a general principle: real kernel locks are adaptive. They try to be cheap when uncontended, fair and scalable when contended, and cooperative when virtualized. No single mechanism achieves all three perfectly.

## The cost model: what actually dominates

To reason about kernel lock performance, separate the costs into categories.

First, there is the atomic operation latency. A compare-and-exchange or exchange has a fixed cost, often tens of cycles even in the best case. On a contended cache line, it is much higher.

Second, there is cache-line transfer. When a CPU acquires exclusive ownership of a line, the line must be invalidated in other caches. If the line is in a remote socket's cache, the transfer crosses the interconnect. This cost can be hundreds of cycles and is not hidden by out-of-order execution in the same way as a normal cache miss.

Third, there is queue management. MCS and qspinlocks add pointer manipulation, per-CPU node access, and handoff stores. These costs are small compared to coherence traffic under high contention, but they are not zero. Under low contention, a simple test-and-set lock may outperform a queue lock because it avoids the queue setup entirely.

Fourth, there is the critical section itself. If the critical section is shorter than the cache-line transfer time, the lock overhead dominates. If the critical section is long, the lock protocol matters less, but the risk of preemption and priority inversion increases.

Fifth, there is NUMA distance. A lock word or queue node on a remote node is more expensive to access than a local one. MCS-style local spinning helps because waiters poll their own nodes. But the tail pointer and the handoff path still cross the interconnect. On a large system, the topology of the lock matters as much as the algorithm.

## NUMA considerations and the limits of queue locks

NUMA changes the optimal lock design. In a uniform-memory-access machine, the distance to any cache line is roughly the same. In a NUMA machine, a cache line can be local, remote, or in a shared last-level cache that is itself partitioned. The cost of a remote cache-line transfer can be several times the cost of a local one.

MCS and qspinlocks reduce remote polling by making waiters spin on local nodes. That is a major win. But they do not eliminate remote access. The tail pointer is global. Every acquisition that contends must atomically update it. The previous tail may be on a remote node. The handoff writes to the next waiter's node, which may also be remote. The queue is logically distributed, but its links are not topology-aware.

This has led to NUMA-aware locks such as cohort locks and hierarchical locks. The idea is to group waiters by node, let them contend locally, and then have one representative per node contend globally. That reduces cross-socket traffic at the cost of additional complexity and potential unfairness between nodes. Kernel subsystems that protect globally shared data may still use a single global lock, but they often try to shard or replicate the protected state to avoid the global lock entirely.

There are also practical concerns beyond the lock algorithm. False sharing can destroy performance if a lock shares a cache line with frequently written data. Locks should be aligned to cache lines. Per-CPU queue nodes should not share lines with unrelated per-CPU data. Interrupt affinity matters: if a CPU is interrupted while holding a lock, the critical section can be delayed. Disabling interrupts around a spinlock is common, but it does not prevent NMIs or hypervisor preemption.

The next section examines cohort locks, NUMA-aware hierarchical locking, and how kernel subsystems choose between sharding, per-CPU data, and global locks. It also looks at the interaction between lock design and scheduler behavior, including lock holder preemption and the cost of spinning in virtualized environments.

## Cohort locks: hierarchy as a contention filter

A single MCS queue is fair and local, but its tail pointer is a global rendezvous point. On a large NUMA system, every contended acquisition must atomically update that tail, and every handoff may cross a socket boundary. The queue reduces polling traffic, but it does not make the lock topology-aware. Cohort locks address that gap by introducing hierarchy.

The core idea is simple. Instead of one global queue, the lock has a local queue per NUMA node or per cluster of cores. A waiter first contends on its local queue. When it reaches the head of that local queue, it becomes the node's representative and contends on a global queue. The global queue has one entry per node, not one per CPU. When the global lock is released, the next node representative acquires it and then passes the lock to the next waiter in its local queue.

This two-level structure filters contention. Most of the time, a CPU spins on a local lock word or local queue node. Cross-node traffic is generated only when a node's representative changes or when the global lock changes hands. The number of global contenders is bounded by the number of nodes, not the number of CPUs. On a four-socket machine with 128 cores, that is a reduction from 128 potential global waiters to four.

The trade-offs are equally important. Cohort locks are more complex than MCS or qspinlocks. They need per-node state, a global queue, and a protocol for moving waiters between levels. They can be less fair than a single FIFO queue because a node with many waiters may hold the global lock longer, or because a node that just released the global lock may immediately reacquire it if its local queue is non-empty. Some implementations add fairness mechanisms, such as rotating the global queue or limiting how many local waiters a node can drain before releasing the global lock.

Cohort locks also have a memory footprint. Each node needs a local lock structure and a global queue node. If the lock is embedded in a hot data structure, that footprint matters. If the lock is allocated separately, the allocation and NUMA placement of the lock itself become part of the performance problem. A lock allocated on node 0 but used mostly by node 1 will generate remote traffic even if the algorithm is perfect.

There are several variants. A hierarchical MCS lock applies the same idea recursively: local queues at the socket level, then a global queue, and possibly an intermediate queue at the die or cluster level. A NUMA-aware qspinlock can encode a node identifier in the tail index and use per-node queue nodes. The common theme is that the lock's data structures should mirror the machine's topology. The lock should not force every CPU to communicate with every other CPU through a single cache line.

## Sharding, replication, and per-CPU data

Queue-based locks make contention orderly, but they do not make contention disappear. The best way to reduce lock cost is often to avoid the lock. Kernel developers do this through sharding, replication, and per-CPU data.

Sharding splits one logical resource into many independently locked pieces. A hash table with one lock per bucket is a classic example. A page allocator with per-node free lists is another. Each shard has its own lock, so CPUs on different nodes usually contend on different cache lines. The total lock traffic scales with the number of shards, up to the point where the workload's access pattern becomes skewed.

Sharding has costs. It increases memory overhead. It complicates operations that need a consistent view of the whole resource, such as statistics, resizing, or global reclamation. It can also introduce false sharing if shards are packed too closely. A shard lock should be aligned to a cache line, and the data it protects should not share that line with another shard's lock.

Replication goes further. Instead of splitting the resource, each CPU or node keeps a private copy and synchronizes periodically. Per-CPU counters are the canonical example. A CPU increments its own counter without any atomic operation. A reader sums all per-CPU counters, accepting a snapshot that may be slightly stale. This is cheap and scalable, but it changes the consistency model. The sum is not a linearizable value at every instant.

Per-CPU data is especially effective for write-mostly data. It removes the cache-line ping-pong entirely because each CPU writes to its own line. The cost moves to the read side, where a reader must collect data from many CPUs. If reads are rare and writes are frequent, per-CPU data wins. If reads are frequent and writes are rare, a read-mostly synchronization mechanism such as RCU or a seqlock may be better.

RCU allows readers to access a data structure without locking, while writers publish new versions and wait for a grace period before freeing old ones. It is not a spinlock replacement for all cases, but it is a powerful way to avoid lock contention on read-mostly paths. Seqlocks allow readers to retry if a writer increments a sequence counter during the read. They are useful when the protected data is small and the read side can tolerate retries.

The choice between queue locks, sharding, replication, and read-mostly mechanisms is a design decision about the workload. A queue lock is appropriate when the critical section must be globally exclusive and short. Sharding is appropriate when the resource can be partitioned. Replication is appropriate when approximate or eventually consistent views are acceptable. RCU is appropriate when reads dominate and writers can afford grace periods. None of these is universally better.

## Lock holder preemption and scheduler interaction

Spinlocks assume that the lock holder is running. If the holder is preempted, every waiter spins without progress. In a native kernel, spinlocks usually disable preemption, so a holder cannot be preempted by the kernel scheduler. But it can still be interrupted by an interrupt handler, an NMI, or a hypervisor. In a virtual machine, the hypervisor can preempt a vCPU even if the guest kernel has preemption disabled. This is lock holder preemption, and it can waste enormous amounts of CPU time.

Consider a guest with two vCPUs on one physical core. vCPU A holds a spinlock and is descheduled by the hypervisor. vCPU B spins on the lock. The hypervisor schedules vCPU B, but B cannot make progress because A is not running. B burns its entire time slice spinning. When A finally runs, it releases the lock, and B acquires it. The work done by B while spinning is pure waste. On an oversubscribed host, this pattern can collapse throughput.

Paravirtualized spinlocks address this by making the guest aware that it is virtualized. Instead of spinning indefinitely, a waiter can issue a hypercall to yield the vCPU or to indicate that it is waiting for a lock. The hypervisor can then schedule the lock holder sooner. Linux's paravirtualized qspinlock uses a small shared structure between the guest and the hypervisor. When a vCPU is about to spin, it can set a flag. The hypervisor may then halt the vCPU or perform a directed yield to the lock holder.

The details vary. Some hypervisors support halt polling, where a halted vCPU is periodically checked for wakeups. Others support yield-to-holder, where the waiter tells the hypervisor which vCPU holds the lock. The guest must be careful not to yield too eagerly, because a yield hypercall is expensive. The optimal policy depends on the critical section length, the number of vCPUs per physical CPU, and the hypervisor's scheduler.

Even outside virtualization, scheduler interaction matters. A high-priority real-time task that spins on a lock held by a low-priority task can suffer priority inversion. Priority inheritance protocols can help, but they are not universally used for spinlocks in the Linux kernel. Instead, kernel code often disables interrupts or uses per-CPU data to avoid sharing locks between priority classes. The scheduler's need for runqueue locks is a good example: runqueue locks are per-CPU or per-node, and the scheduler is carefully designed to avoid holding them across long operations.

Interrupt affinity also affects lock behavior. If a CPU is interrupted while holding a lock, the handler may try to acquire the same lock, causing a deadlock unless interrupts are disabled. That is why spinlock acquisition often disables interrupts on the local CPU. But disabling interrupts does not prevent NMIs or machine checks. It also increases interrupt latency. The kernel must balance lock safety against latency.

## Observability and tuning

Lock contention is often invisible until it dominates. A system can have low CPU utilization and still be slow because CPUs are spinning on locks. Observability is therefore part of lock design.

At the hardware level, performance counters can show cache-line transfers, remote NUMA accesses, and stalled cycles. A high rate of remote cache-to-cache transfers on a lock line is a clear signal. At the kernel level, lockdep detects deadlocks and lock ordering violations. Lock statistics can count acquisitions, contentions, and wait times. Tracing tools can record when a lock is acquired and released, and BPF programs can sample spin loops or measure hold times.

Tuning follows from the diagnosis. If a lock is contended, the first question is whether the protected data can be sharded or replicated. If not, the next question is whether the lock is aligned and placed on the right NUMA node. A lock that is used mostly by one node should be allocated on that node. If the lock is truly global, a queue lock or cohort lock may reduce coherence traffic. If the system is virtualized, paravirtualized spinning may be necessary.

CPU isolation and interrupt affinity can also help. If a CPU is dedicated to a latency-sensitive task, moving interrupts away from it reduces the chance that it is interrupted while holding a lock. If a lock is held by a task on a remote node, migrating the task closer to the lock can reduce handoff latency. These are not lock algorithm changes, but they change the cost model in which the algorithm runs.

## The cost of contention under NUMA: a mental model

It helps to have a compact mental model. The cost of a contended lock acquisition is roughly the sum of four terms: the atomic operation latency, the coherence transfer cost, the queue management cost, and the critical section time. Under NUMA, the coherence transfer and queue management terms are multiplied by a distance factor.

The atomic operation latency is the cost of the compare-and-exchange or exchange itself. It is paid on every acquisition attempt, whether the lock is contended or not. The coherence transfer cost is paid when the lock word or a queue node moves between caches. It is high when the line is remote and low when it is local. The queue management cost is the cost of enqueueing, linking, and handing off. It is small per operation but can add up if the queue is long. The critical section time is the time the holder spends inside the lock. If the critical section is longer than the coherence transfer, the lock protocol is not the bottleneck. If it is shorter, the protocol dominates.

Contention also has a queueing effect. As more CPUs contend, the queue length grows. The wait time for the last CPU in the queue is roughly the queue length times the service time. The service time includes the critical section and the handoff overhead. If the critical section is short, the handoff overhead can be a large fraction of the service time. That is why queue locks focus on making the handoff cheap and local.

NUMA distance changes the constants. A local cache-line transfer might take tens of cycles. A remote transfer might take hundreds. A queue handoff that crosses sockets may include a remote write and a remote read. The algorithm can reduce the number of remote operations, but it cannot make them local. The only way to eliminate them is to change the data placement or the locking granularity.

This model explains why no single lock is optimal. A test-and-set lock is cheap when uncontended but terrible under contention. A ticket lock is fair but globally coupled. An MCS lock is local for waiters but has a global tail. A qspinlock is compact and adaptive but still has a global tail. A cohort lock reduces global traffic but adds hierarchy. Sharding and per-CPU data avoid the lock entirely but change consistency. The right choice depends on the critical section length, the contention level, the NUMA topology, and the virtualization environment.

The next section examines how these trade-offs appear in specific kernel subsystems, including the scheduler, memory management, and networking, and how lock design interacts with scalability techniques such as read-copy update and per-CPU allocation.

## Locking patterns in the Linux scheduler

The scheduler is one of the most lock-sensitive parts of the kernel because it runs on every CPU, at every priority, and often from interrupt context. Its primary lock is the per-CPU runqueue lock, `rq->lock`. This is a raw spinlock, meaning it is not converted to a sleeping lock even in PREEMPT_RT kernels. The choice is deliberate: the scheduler must be able to take this lock from contexts where sleeping is impossible, including wakeup paths that may run in interrupt context.

Because each CPU has its own runqueue, the fast path of enqueueing and dequeueing a task touches only a local lock. A task wakeup on the same CPU can acquire the local runqueue lock, insert the task, and release the lock without crossing a socket boundary. That locality is essential. If the runqueue lock were global, every wakeup on a large machine would serialize on one cache line.

The scheduler does not always stay local. Load balancing deliberately reaches across CPUs. A load balancer running on one CPU may need to inspect or modify another CPU's runqueue. It cannot simply take one remote runqueue lock and then another in arbitrary order, because two CPUs doing that concurrently could deadlock. The kernel solves this with a strict lock ordering based on CPU address. `double_lock_balance` acquires the two runqueue locks in address order, so a cycle is impossible. This is a simple but critical example of how lock ordering protocols prevent deadlock in a subsystem that must touch multiple per-CPU structures.

NUMA balancing adds another layer. The scheduler periodically unmaps pages or changes NUMA hints based on task placement. These operations interact with memory-management locks and with the runqueue lock. The ordering rules between scheduler locks and MM locks are carefully documented and enforced by lockdep. A violation can produce a deadlock that only appears under specific migration and reclaim patterns, which is why lockdep annotations are not optional in this code.

The scheduler also uses `rq->lock` to protect priority arrays, load statistics, and clock state. Some of these fields are read frequently from other CPUs. The kernel uses per-CPU data and RCU where possible, but the runqueue lock remains the serialization point for state transitions. The design lesson is that per-CPU locking scales only when the workload is mostly local. Cross-CPU operations, such as migration, load balancing, and affinity changes, must be rare or carefully batched.

## Memory management: allocator, page cache, and reclaim

Memory management is a collection of locking regimes rather than one lock. The buddy allocator uses a per-zone lock, `zone->lock`, to protect free lists and page metadata. Zones are NUMA-aware: a zone belongs to a node, so a CPU allocating from its local node usually takes a local zone lock. The fast path, however, does not take the zone lock at all. It uses per-CPU pagesets, which are small caches of free pages. A CPU can allocate and free pages from its pageset with preemption disabled and no global lock. Only when the pageset is empty or full does the allocator fall back to the zone lock.

This two-tier design is a recurring pattern. The per-CPU cache absorbs the common case, and the shared lock handles refill and drain. The shared lock is still a contention point under memory pressure, because many CPUs may refill pagesets simultaneously. The kernel mitigates this by batching, by using per-node lists, and by allowing the pageset to hold a batch of pages rather than a single page.

The slab allocator follows a similar philosophy. SLUB, the default allocator, keeps a per-CPU freelist for each slab cache. The fast path allocation is a compare-and-exchange on the per-CPU freelist pointer, with preemption disabled. There is no lock in the common case. When the per-CPU slab is exhausted, the allocator takes a per-node partial list lock to obtain a new slab. That lock is less hot than a global allocator lock, but it can still be contended on large machines with many CPUs allocating from the same cache.

Page-cache and page-table locking show a different trade-off. Page tables use split page-table locks, often called `pte locks`. Each page-table page has its own spinlock, so modifications to different parts of the address space can proceed in parallel. The `mmap_lock` is not a spinlock; it is a read-write semaphore that protects the shape of the address space. Page faults take it for read, while `mmap`, `munmap`, and `mprotect` take it for write. This is a sleeping lock because page faults can sleep, allocate memory, and perform I/O.

The LRU and reclaim paths use per-node and per-memcg locks. The LRU list lock protects page eviction ordering. Under heavy reclaim, many CPUs may try to isolate pages from the same LRU list. The kernel reduces contention by using per-node LRU locks, by batching page isolation, and by allowing direct reclaim to operate on local pages first. Memcg adds another dimension: each memory cgroup can have its own LRU lists and locks, so reclaim for one cgroup does not necessarily contend with another.

The page cache itself is protected by the mapping's xarray lock and by per-folio locks. A read of a cached page can often proceed without taking a global lock, using RCU or the xarray's internal synchronization. A write must lock the folio, update the page, and mark it dirty. The dirty-page tracking uses per-CPU counters and per-node writeback lists. The design tries to keep the common read path lockless and the write path local.

## Networking: softirq, qdisc, and socket locks

Networking runs in softirq context, where sleeping is illegal. The network stack therefore relies heavily on spinlocks, per-CPU data, and RCU. NAPI instances are per-CPU and per-queue. A driver's receive path usually runs on the CPU that handles the interrupt, and it processes packets from a per-queue ring without a global lock. This is why multiqueue NICs scale: each queue has its own NAPI instance, its own ring, and often its own CPU affinity.

The queuing discipline layer, or qdisc, is more centralized. A network device has a qdisc, and the root qdisc lock serializes enqueue and dequeue operations. On a multiqueue device, the kernel can use multiple qdiscs, one per hardware queue, which reduces contention. But a single qdisc with many CPUs sending packets can become a bottleneck. The lock protects queue state, statistics, and configuration. Some qdiscs use lockless enqueue paths for specific cases, but the general design still depends on the qdisc lock for ordering and accounting.

Socket locks are another major area. Each socket has a `sk_lock`, which protects the receive queue and socket state. The lock has a softirq variant because packet processing can run in softirq context. The TCP stack uses additional locks: the established hash table is protected by per-bucket locks, the bind hash table has its own bucket locks, and the listener has a lock for incoming connections. These locks are sharded by hash bucket, so different connections usually contend on different cache lines.

RCU is pervasive in networking. Route tables, neighbour tables, and many protocol control blocks are read-mostly and protected by RCU. A packet forwarding lookup can traverse the route table without taking a lock. Writers, such as route updates or neighbour resolution, publish new entries and wait for a grace period before freeing old ones. This keeps the fast path scalable, at the cost of more complex memory reclamation.

Connection tracking and NAT use per-bucket locks and per-CPU counters. The conntrack table is hashed, and each bucket has a lock. A packet lookup computes the hash, takes the bucket lock, and updates the entry. Under heavy traffic, a small number of buckets can become hot if the hash distribution is skewed. The kernel mitigates this with randomized hashing and by sizing the table to the number of CPUs.

## Filesystem and VFS locking

The virtual filesystem layer uses a mix of spinlocks, mutexes, RCU, and seqlocks. Inodes have an `i_lock` spinlock that protects inode metadata, link counts, and state flags. Dentries have a `d_lock` spinlock that protects dentry state and parent/child relationships. These locks are per-object, so operations on different files usually do not contend. The inode hash table and dentry hash table are sharded by bucket, with per-bucket spinlocks.

Path lookup is a hot operation. The VFS uses RCU to walk the dentry cache without taking locks for each component. When a dentry is found and is valid, the lookup can proceed without acquiring `d_lock`. If the dentry needs to be instantiated or revalidated, the code falls back to locking. Mount namespaces use a seqlock, so readers can traverse mount points without blocking writers.

Filesystem-specific locking can be more complex. Journaling filesystems such as ext4 and XFS have journal locks, transaction locks, and buffer-head locks. XFS uses per-AG locks and per-inode locks to scale across allocation groups. Ext4 uses per-block-group locks and a journal lock for metadata updates. These locks are designed around the on-disk layout, and their contention patterns depend on the workload: metadata-heavy workloads stress directory and inode locks, while data-heavy workloads stress page-cache and extent locks.

The page cache is shared between the VFS and memory management. A file read that hits the cache can often be satisfied without taking a filesystem lock. A write must lock the folio, update the page, and mark it dirty. The writeback path uses per-node and per-bdi structures to flush dirty pages without a global lock. This separation between the read path and the write path is a key scalability technique: reads are made lockless or read-mostly, while writes are batched and localized.

## Lock-avoidance mechanisms: RCU, seqlocks, per-CPU data, and lockless structures

Many kernel scalability problems are solved by not using a lock at all. RCU is the most important example. An RCU read-side critical section can access a data structure without acquiring a lock. Writers use publication and deferral: they create a new version, atomically replace the pointer, and wait for a grace period before freeing the old version. The grace period guarantees that all pre-existing readers have finished. RCU is used for route tables, dentry caches, security hooks, and many other read-mostly structures.

Seqlocks are another lock-avoidance mechanism. A writer increments a sequence counter before and after modifying data. A reader reads the counter, reads the data, and then re-reads the counter. If the counter changed or is odd, the reader retries. Seqlocks are useful when the data is small and the read side can tolerate retries. The kernel uses them for timekeeping, mount namespaces, and some statistics.

Per-CPU data eliminates sharing entirely for write-mostly data. A CPU increments its own counter without atomics. A reader sums all per-CPU counters, accepting a snapshot that may be slightly stale. This is cheap and scalable, but it changes the consistency model. The kernel uses per-CPU data for statistics, allocator caches, and network packet counters. The cost moves to the read side, where a reader must collect data from many CPUs.

Lockless data structures in the kernel are usually based on RCU, atomics, or both. The kernel's `llist` is a lockless singly linked list for producers that can tolerate a single consumer. The xarray and radix tree use internal synchronization and RCU for lookups. Ring buffers in tracing and networking use producer/consumer indices with memory barriers instead of locks. These structures avoid the cache-line ping-pong of a shared lock, but they require careful attention to memory ordering and reclamation.

Atomics and memory barriers are the building blocks. `smp_load_acquire` and `smp_store_release` provide one-way ordering without a full barrier. `atomic_t` and `atomic64_t` provide read-modify-write operations. The kernel also has `refcount_t` for reference counting with overflow protection. These primitives are not locks, but they are often used to build lockless protocols that replace locks in hot paths.

## Virtualization, real-time, and lock holder preemption

Virtualization changes the cost of spinning. In a guest, a vCPU can be preempted by the hypervisor even when the guest kernel has disabled preemption. If a vCPU is preempted while holding a spinlock, every other vCPU that spins on that lock wastes its time slice. This is lock holder preemption, and it can collapse throughput on an oversubscribed host.

Paravirtualized spinlocks address this by making the guest cooperate with the hypervisor. Instead of spinning indefinitely, a waiter can issue a hypercall to yield the vCPU or to indicate that it is waiting for a lock. The hypervisor can then schedule the lock holder sooner. Linux's paravirtualized qspinlock uses a shared structure between the guest and the hypervisor. When a vCPU is about to spin, it can set a flag. The hypervisor may halt the vCPU or perform a directed yield to the lock holder. The optimal policy depends on the critical section length, the number of vCPUs per physical CPU, and the hypervisor's scheduler.

Real-time kernels face a related problem. A high-priority real-time task that spins on a lock held by a low-priority task can suffer priority inversion. PREEMPT_RT converts most spinlocks into sleeping `rt_mutex` locks with priority inheritance. This allows a low-priority holder to inherit the waiter's priority and run, preventing unbounded inversion. Raw spinlocks remain for contexts that cannot sleep, such as scheduler internals and interrupt handlers. The trade-off is latency versus throughput: sleeping locks can block, but they avoid burning CPU while waiting.

CPU isolation and interrupt affinity are also part of the solution. If a CPU is dedicated to a latency-sensitive task, moving interrupts away from it reduces the chance that it is interrupted while holding a lock. Isolated CPUs can run without the scheduler tick, which reduces lock acquisitions in the scheduler and timekeeping code. RCU callbacks can be offloaded to housekeeping CPUs. These techniques do not change the lock algorithm, but they change the environment in which the lock runs.

## Diagnosing and tuning contention in production

Lock contention is often invisible until it dominates. A system can have low CPU utilization and still be slow because CPUs are spinning on locks. Observability is therefore part of lock design and operation.

At the hardware level, performance counters can show cache-line transfers, remote NUMA accesses, and stalled cycles. A high rate of remote cache-to-cache transfers on a lock line is a clear signal. `perf c2c` can identify contended cache lines and show which CPUs are sharing them. `numastat` can show remote memory accesses. These tools help distinguish lock contention from other bottlenecks.

At the kernel level, lockdep detects deadlocks and lock-ordering violations. Lock statistics can count acquisitions, contentions, and wait times. `perf lock` and BPF programs can trace lock events, measure hold times, and sample spin loops. Tracepoints such as `lock:lock_acquire`, `lock:lock_release`, and `lock:lock_contended` provide detailed timelines. A BPF script can aggregate contention by lock address, call stack, and CPU.

Tuning follows from the diagnosis. If a lock is contended, the first question is whether the protected data can be sharded or replicated. If not, the next question is whether the lock is aligned and placed on the right NUMA node. A lock used mostly by one node should be allocated on that node. Per-CPU queue nodes should be in per-CPU memory and not share cache lines with unrelated data. False sharing can destroy performance even when the lock algorithm is optimal.

Batching is another effective technique. Instead of taking a lock for every small operation, the kernel can accumulate work and take the lock once. The page allocator batches pageset refills. The network stack batches packets. The scheduler batches load updates. Batching amortizes the lock overhead and reduces the number of coherence transfers.

Finally, adaptive and optimistic strategies can help. Mutexes use optimistic spinning: a waiter spins briefly hoping the holder will release soon, then sleeps if it does not. This works well when critical sections are short and the holder is running. Read-write locks can use similar strategies. For spinlocks, the qspinlock pending bit is a form of adaptivity, allowing a waiter to claim the lock without enqueueing when contention is light. Future designs may make locks more topology-aware, using node identifiers and hierarchical queues to keep cross-socket traffic proportional to the number of nodes rather than the number of CPUs.

## Hardware transactional memory and lock elision

Hardware transactional memory (HTM) offers an alternative path for short critical sections: execute them speculatively and commit atomically, or abort and retry. In a lock-elision scheme, a CPU reads the lock word inside a transaction and, if the value indicates unlocked, proceeds with the critical section without writing the lock. If another CPU writes the lock word or a conflicting address, the transaction aborts. The CPU then falls back to the normal acquire path. The appeal is that uncontended acquisitions avoid the exclusive cache-line transfer that a compare-and-exchange would require. The lock word remains shared in read-only state, and multiple CPUs can execute elided critical sections concurrently as long as their data accesses do not conflict.

The reality is more constrained. HTM capacity is limited. A critical section that touches too many cache lines aborts due to capacity, not conflict. False conflicts occur when two CPUs access different data that maps to the same cache line or the same transaction tracking resource. Interrupts, NMIs, and hypervisor preemption can abort transactions at arbitrary points. Nested transactions may be unsupported or may flatten, changing abort behavior. The fallback path must be correct under all abort reasons, and the elision must not break fairness or forward progress. In a kernel, these constraints are severe. A transaction cannot span a context switch. It cannot survive an interrupt that touches the same lock. It cannot be used in code that must disable interrupts or that runs in NMI context. For these reasons, HTM in kernel locking has been explored mainly for read-mostly locks, optimistic concurrency, and user-space mutexes, not for the core spinlock fast path. Even where it is available, it is an optimization layered on a correct lock, not a replacement for the lock's memory-ordering and fairness guarantees.

## Locking across heterogeneous compute and device memory

Modern servers increasingly attach accelerators, smart NICs, and CXL memory devices to the same coherent domain as CPUs. This changes what a lock protects and where its cache line resides. A lock word may be in host DRAM, in device-local memory, or in a shared CXL memory pool. Atomics may be supported natively, emulated, or unavailable. The latency to a remote device can be an order of magnitude higher than a remote NUMA node, and the coherence protocol may not include device caches in the same way as CPU caches.

Kernel drivers that manage devices often use spinlocks to protect command queues, doorbell registers, and completion state. Those locks are usually allocated in host memory, but the data they protect may live in device memory. A spinlock cannot make an MMIO write atomic. It can only serialize the CPU-side sequence of writes and barriers. If the device also updates shared state, the driver must use producer/consumer indices, doorbell writes, and memory barriers rather than assuming that a lock covers the device. For example, a network or storage queue may use a head index written by the device and a tail index written by the CPU. The CPU publishes a new tail with a release barrier, then writes a doorbell register. The device observes the tail and processes entries. The lock, if any, protects only the CPU-side submission path, not the device's concurrent read.

Coherent interconnects such as CXL.cache and CXL.mem allow devices to participate in cache coherence, but the performance characteristics differ. A lock line that migrates between a CPU socket and a device can incur long transfer times. Queue-based locks help because waiters spin on local nodes, but the tail pointer and handoff may still cross the device link. For heterogeneous systems, a better pattern is often to avoid sharing the lock across the boundary. Each side can have its own queue and use doorbells or interrupts to signal the other. The synchronization becomes message passing rather than shared-memory locking. When shared-memory locking is unavoidable, the lock should be placed in memory that is local to the dominant contenders, and the design should assume that remote atomics are expensive.

## Memory models, formal verification, and lock correctness

Lock algorithms are subtle because they rely on memory ordering. The MCS enqueue must initialize a node before publishing it through the tail pointer. If the initialization is reordered after the exchange, another CPU can observe a partially initialized node. The handoff must ensure that the critical section's writes are visible before the next CPU enters. On x86, total store order and locked instructions provide many of these guarantees implicitly. On Arm and RISC-V, acquire and release semantics must be explicit. A missing `smp_store_release` in the unlock path or a missing `smp_load_acquire` in the lock path can produce a lock that appears correct in testing but fails under load on a weakly ordered machine.

The Linux kernel memory model (LKMM) exists to reason about these cases. It defines ordering rules for `READ_ONCE`, `WRITE_ONCE`, `smp_load_acquire`, `smp_store_release`, `smp_mb`, and dependencies. Litmus tests can be written and checked with tools such as herd7 to see whether a proposed lock protocol allows forbidden outcomes. A lock's correctness proof must show mutual exclusion, deadlock freedom, and some progress property. Mutual exclusion is usually the easiest: only one CPU can observe the lock as acquired. Deadlock freedom requires that the queue cannot form a cycle and that a holder always releases. Progress is harder. A queue lock may be starvation-free for waiters that remain runnable, but a preempted holder can delay everyone. A paravirtualized lock may yield, which changes the progress assumptions.

Formal verification of a production lock must include all configurations. The same C code may compile to different atomic sequences on x86, Arm, RISC-V, and Power. It may be combined with paravirtualization, preemption, interrupt disabling, and lockdep instrumentation. A proof for the base algorithm is not enough if the paravirt slow path can race with the native fast path. Model checking tools such as Spin or TLA+ can explore small configurations, but the state space grows quickly with queue length and memory model details. In practice, verification is a combination of litmus testing, runtime assertions, lockdep, and stress testing under virtualization and preemption. The lesson is that lock correctness is not a property of the C code alone; it is a property of the code, the compiler, the architecture's memory model, and the execution environment.

## Energy, thermal, and power-aware locking

Lock contention is not only a latency problem. Spinning burns power. A CPU that spins on a lock executes a tight loop, often with an atomic load or a pause instruction. The loop keeps the core active, consumes dynamic power, and can prevent the core from entering a low-power state. On a large NUMA machine, the coherence traffic generated by spinning also consumes interconnect power. Queue locks reduce polling traffic by making waiters spin on local nodes, but they do not eliminate the fact that waiters are running.

The `cpu_relax` primitive is the first line of defense. On x86 it is the `pause` instruction, which delays the pipeline and reduces power while improving SMT fairness. On Arm it is `yield`, on Power it is `or 27,27,27`. These instructions do not sleep; they simply make the spin loop less aggressive. Some architectures provide `monitor` and `mwait`, which allow a CPU to sleep until a cache line is written. A lock implementation can use `mwait` to wait on the lock word, waking when the holder releases. This saves power but adds wakeup latency and requires a fallback if `mwait` is unavailable or if the wait is interrupted. In virtual machines, a halted vCPU is even better: the hypervisor can schedule other work, and the guest does not burn a time slice spinning. Paravirtualized locks use halt or yield hypercalls for this reason.

Power management interacts with lock hold times. If the CPU frequency drops due to thermal throttling, the lock holder runs slower, so the critical section takes longer, so waiters spin longer. That can create a feedback loop: contention generates heat, heat reduces frequency, reduced frequency increases hold time, and hold time increases contention. The loop is bounded by the critical section's instruction count and by the scheduler's ability to migrate waiters, but it can still hurt throughput. Energy-aware locking tries to break the loop by making waiters sleep or yield when the expected wait exceeds a threshold. The threshold depends on the critical section length, the cost of a context switch, and the power state transition latency. For short critical sections, spinning is more energy-efficient than sleeping because the sleep and wakeup overhead dominates. For long critical sections, sleeping is better. The kernel's mutex optimistic spinning uses a similar heuristic: spin briefly, then sleep.

Thermal effects are also local. A contended lock line may bounce between two sockets, heating the interconnect and the last-level cache slices that track it. A queue lock spreads the wait state across per-CPU nodes, which reduces hot spots on the lock line but may create hot spots on the queue nodes if they share cache lines with other data. Alignment and padding are therefore not just performance optimizations; they are power and thermal optimizations. A lock that shares a line with a frequently written counter can cause the line to bounce even when the lock is uncontended, wasting both energy and bandwidth. The same principle applies to per-CPU queue nodes: they should be isolated on their own cache lines, especially on systems with many CPUs.

## Open problems in parallel kernel locking

Several problems remain open. One is how to make locks topology-aware without adding unacceptable complexity. Cohort locks reduce cross-socket traffic, but they need per-node state and a fairness policy. A qspinlock with a node identifier in the tail index is simpler, but it still has a global tail. A fully distributed lock that avoids a global rendezvous point would need a different progress guarantee, perhaps based on a token or a logical clock. Such a lock would be harder to verify and might have worse behavior under low contention.

Another open problem is the interaction between locking and heterogeneous memory. As CXL and device memory become more common, the cost of a remote atomic will vary by orders of magnitude. A lock that is optimal for DRAM may be poor for a memory pool attached through a high-latency link. Adaptive locks could measure the cost of remote operations and choose between local spinning, remote queueing, and yielding. The measurement itself costs time, so the adaptation must be coarse-grained and stable.

A third problem is verification under weak memory models and virtualization. Litmus tests cover small cases, but production locks have many configurations. A proof that a lock is correct on x86 TSO does not automatically transfer to Arm. A proof for native execution does not cover a hypervisor that can preempt a vCPU at any instruction. Better tools and abstractions are needed to compose proofs across architectures and execution environments. Until then, kernel developers rely on careful review, lockdep, and stress testing, which is effective but not exhaustive.

Finally, there is the question of whether locks should be visible to the scheduler. A waiter that spins does not tell the scheduler that it is blocked. A waiter that sleeps does, but at the cost of a context switch. Some systems use adaptive spinning with scheduler hints, such as vCPU preemption detection or lock holder preemption avoidance. Making the scheduler aware of lock contention could improve both latency and energy, but it would couple two complex subsystems. The design space is large, and the right answer likely depends on the workload, the hardware topology, and the virtualization environment.
