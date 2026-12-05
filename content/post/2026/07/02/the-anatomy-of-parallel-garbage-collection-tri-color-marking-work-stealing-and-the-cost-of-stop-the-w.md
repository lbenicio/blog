---
title: "The Anatomy of Parallel Garbage Collection: Tri-Color Marking, Work Stealing, and the Cost of Stop-the-World Pauses"
description: "A deep dive into the design and engineering of parallel garbage collectors, covering tri-color marking, work-stealing load balancing, write barriers, and the real costs of synchronization and pause times."
date: "2026-07-02"
author: "Leonardo Benicio"
tags: ["garbage collection","parallel computing","systems design","memory management","concurrency"]
categories: ["Computer Science","Systems Engineering","Parallel Computing"]
draft: false
cover: "https://cdn.lbenicio.dev/static/images/blog/the-anatomy-of-parallel-garbage-collection-tri-color-marking-work-stealing-and-the-cost-of-stop-the-w-2026-07-02.jpg"
coverAlt: "A diagram of a parallel garbage collector showing CPU cores with work-stealing deques, tri-color marking, and write barriers on a heap memory layout."
---

# The Anatomy of Parallel Garbage Collection: Tri-Color Marking, Work Stealing, and the Cost of Stop-the-World Pauses

Memory management is one of the most consequential design decisions in any runtime system. For decades, automatic garbage collection (GC) has been the default in managed languages—Java, C#, Go, JavaScript, and many others—because it eliminates a whole class of use-after-free and double-free bugs while simplifying application logic. But GC is not free. It consumes CPU cycles, touches memory, and—most notoriously—can introduce pauses that break latency-sensitive applications.

The past fifteen years have seen a dramatic shift: garbage collectors that were once single-threaded and stop-the-world (STW) have become parallel, concurrent, and incremental. Modern collectors like G1, ZGC, Shenandoah, and Go’s concurrent collector overlap collection work with application execution, aiming to keep pause times under a few milliseconds even on multi-terabyte heaps. Underneath these engineering marvels lie core algorithmic ideas: tri-color marking, work-stealing schedulers, load barriers, and sophisticated memory fences.

This article dissects the anatomy of parallel garbage collection. We will explore how parallel and concurrent collectors work, why certain synchronization costs are unavoidable, and what trade-offs designers make when balancing throughput, latency, and memory overhead. The focus is on the fundamental mechanisms rather than the specifics of any single implementation, though we will draw examples from real systems where illuminating.

## Why Parallel GC?

A stop-the-world collector pauses all application threads (mutators) while it traces the heap, identifies unreachable objects, and reclaims their memory. For small heaps and short-lived applications, this is perfectly acceptable. But as heaps grow to tens or hundreds of gigabytes, the time to trace all live objects—and the time to move or free dead ones—grows proportionally. A full GC pause of several seconds is catastrophic for a web server, a trading system, or a database.

Parallelism attacks the problem from two angles:

1. **Parallel collection**: Use multiple GC threads to perform the marking and compaction phases simultaneously. This reduces the wall-clock time of a pause by a factor roughly equal to the number of cores, minus overheads.
2. **Concurrent collection**: Let application threads continue running while GC threads work, using synchronization primitives (barriers, read/write barriers) to maintain correctness. This eliminates long pauses but adds overhead to every memory access and complicates the collector’s logic.

Most modern collectors combine both: they use parallel threads for the phases that must pause, and concurrent phases for the bulk of the work. The result is a spectrum of designs with different trade-offs.

## The Tri-Color Abstraction

At the heart of all tracing collectors is the concept of reachability. An object is live if it is reachable from a set of roots (thread stacks, global variables, registers). The collector’s job is to find all live objects and reclaim the rest. The classic algorithm for this is mark-and-sweep, which traverses the object graph starting from roots, marking visited objects, and then sweeping the heap for unmarked ones.

Parallel and concurrent collectors rely on an abstraction called **tri-color marking**. Each object is assigned one of three colors:

- **White**: Not yet visited. Initially, all objects are white. At the end of marking, white objects are unreachable and can be reclaimed.
- **Grey**: Visited but not all of its outgoing references have been scanned. Grey objects form the frontier of the traversal.
- **Black**: Visited and all outgoing references have been scanned. Black objects are known to be reachable and fully processed.

The collector maintains a set of grey objects (often a work queue or stack). The marking loop repeatedly removes a grey object, scans its references, and for each white referent, colors it grey and adds it to the grey set. When the grey set is empty, all reachable objects are black, and white objects are garbage.

In a single-threaded STW collector, this is straightforward. In a parallel collector, multiple threads process the grey set concurrently, requiring synchronization on the queue. In a concurrent collector, mutators run simultaneously and may mutate the object graph, potentially violating the tri-color invariant: **no black object may point to a white object**. If a black object gains a reference to a white object, that white object might be missed by the collector and incorrectly reclaimed.

To maintain the invariant, concurrent collectors use **write barriers** (also called insertion barriers) or **read barriers** (load barriers). A write barrier is code inserted by the compiler before a pointer store. It typically does one of two things:

- **Incremental update**: If a black object is modified to point to a white object, the collector re-colors the black object grey (or records the reference in a remembered set) so that the white object will be scanned later. This is used in card-marking collectors like G1.
- **Snapshot-at-the-beginning (SATB)**: When a reference is overwritten, the old value is recorded (e.g., pushed onto a mark stack) so that objects reachable at the start of marking are not missed. This is used in G1 and Shenandoah.

Read barriers are used in collectors that move objects concurrently (like ZGC and Shenandoah). They intercept every load of an object reference and may perform work such as loading the forwarding pointer, self-healing the reference, or marking the object. Read barriers are more expensive per access but enable concurrent compaction.

## Work Stealing for Load Balancing

In a parallel collector, the grey set is partitioned among GC threads. A naive approach is to use a single global queue protected by a lock, but this becomes a bottleneck as core counts increase. Modern collectors use **work-stealing deques** (double-ended queues) to distribute work efficiently.

Each GC thread maintains its own deque of grey objects. When a thread needs work, it pops from the bottom of its own deque (LIFO order, which improves locality). If its deque is empty, it attempts to steal from the top of another thread’s deque (FIFO order, which reduces contention). Work stealing is dynamic and decentralized, providing excellent load balancing with low overhead.

The Cilk work-stealing scheduler popularized this approach, and it is now used in many parallel GCs, including those in .NET, Go, and the JVM. The key insight is that the cost of stealing is amortized over the amount of work transferred. A steal operation involves atomic operations and synchronization, but it moves a whole subtree of the object graph, so the overhead is negligible relative to the marking work.

However, work stealing in GC has a subtlety: the objects in a deque are not independent tasks; they are references to be scanned. The order in which they are processed affects memory locality and the rate at which the grey set grows. Collectors often use depth-first traversal (LIFO) to keep the working set small and cache-friendly, while stealing from the opposite end (FIFO) to balance load.

## The Cost of Synchronization

Parallel GC introduces several sources of overhead:

1. **Atomic operations**: Updating the grey set, stealing work, and marking objects require atomic instructions (compare-and-swap, fetch-add). These are expensive—tens to hundreds of cycles—and can serialize execution.
2. **Memory fences**: To ensure visibility of updates across cores, collectors insert memory barriers. On x86, a store-load fence is relatively cheap, but on weaker architectures like ARM, it can be costly.
3. **False sharing**: When two threads modify variables that reside on the same cache line, the cache line ping-pongs between cores, destroying performance. GC data structures must be padded to avoid this.
4. **Load imbalance**: Even with work stealing, the tail of the marking phase may have few grey objects, leaving some threads idle. Dynamic load balancing helps, but the final stages are inherently sequential.

These costs are the price of parallelism. A well-designed collector minimizes them through careful data structure design, batching, and adaptive heuristics.

## Pause Time vs. Throughput: The Fundamental Trade-off

Every GC design makes a trade-off between pause time, throughput, and memory overhead. Stop-the-world collectors have the best throughput: they do not need write barriers or read barriers, and they can use simple, fast algorithms. But they have the worst pause times. Concurrent collectors have low pause times but pay a throughput penalty due to barriers and synchronization. They also require extra memory for forwarding pointers, mark bits, and remembered sets.

Consider the marking phase. In a STW collector, marking is a tight loop over the object graph with no interference. In a concurrent collector, every pointer store by the mutator must be checked by a write barrier. If the barrier is too expensive, application throughput suffers. If it is too cheap, the collector may need to fall back to a STW pause to fix up inconsistencies.

Similarly, concurrent compaction requires read barriers that intercept every reference load. ZGC uses colored pointers and load barriers to achieve sub-millisecond pauses on multi-terabyte heaps, but the barrier adds a few instructions to every load, reducing peak throughput by a few percent. For many applications, that is an acceptable trade.

## The Anatomy of a Parallel Marking Phase

Let’s walk through a simplified parallel marking phase to illustrate the mechanics. Assume we have N GC threads and a heap of objects with references. The collector starts by scanning roots (thread stacks, static variables) and pushing references onto the grey set. Then each GC thread runs a loop:

```
while (true) {
    obj = get_grey_object();
    if (obj == null) break;
    for (ref in obj.references) {
        if (ref.is_white()) {
            ref.mark_grey();
            push_grey(ref);
        }
    }
    obj.mark_black();
}
```

The `get_grey_object` function implements work stealing: it first checks the thread’s local deque, then attempts to steal from others. The `is_white` check and `mark_grey` operations must be thread-safe. Typically, the mark bit is stored in the object header, and setting it uses an atomic compare-and-swap or a relaxed atomic store if the collector can guarantee single-writer semantics per object.

In practice, collectors use a **mark bitmap** separate from the object header to improve cache locality and avoid modifying objects during marking. The bitmap is a contiguous array of bits, one per object, and setting a bit is a simple atomic OR. This is faster than touching the object header, which may be on a different cache line.

After marking completes, the collector performs a sweep or compaction. Sweeping is parallelized by partitioning the heap into chunks and assigning chunks to threads. Compaction is more complex because moving objects requires updating all references. Parallel compaction algorithms like **Lisp 2** or **mark-compact with forwarding pointers** use a two-pass approach: first compute new addresses, then update references. The passes are parallelized, but the update phase requires synchronization to ensure that no thread reads a stale reference.

## Real-World Examples

- **Java’s G1 collector**: A generational, incremental, parallel, and concurrent collector. It uses SATB write barriers, a remembered set for cross-region references, and a work-stealing mark stack. Pause times are typically 10–200 ms, depending on heap size and live data.
- **Shenandoah**: A concurrent compacting collector that uses Brooks pointers (a forwarding pointer in each object) and read/write barriers. It aims for pause times under 10 ms regardless of heap size.
- **ZGC**: Uses colored pointers and load barriers to perform concurrent marking and relocation. Pause times are sub-millisecond, but throughput is somewhat lower due to barrier overhead.
- **Go’s GC**: A concurrent, tri-color, mark-sweep collector with a write barrier. It prioritizes low latency and uses a pacer to adjust GC frequency based on allocation rate.

Each of these collectors embodies the principles we’ve discussed, with different engineering choices reflecting their target workloads.

## What’s Next

In the remainder of this article, we will dive deeper into the mechanics of work-stealing deques, the design of write and read barriers, the challenges of concurrent compaction, and the performance implications of different memory models. We will also examine how modern collectors handle large objects, weak references, and finalizers, and how they adapt to changing application behavior. Finally, we will discuss the future of GC in an era of persistent memory, heterogeneous cores, and increasingly large heaps.

Stay tuned for the next sections, where we will dissect the internals of parallel GC with the rigor they deserve.

## Inside the Work-Stealing Deque

The work-stealing deque is the engine that drives parallel marking. While the concept is simple—each thread has its own deque, and idle threads steal from others—the implementation details determine the collector's scalability and efficiency. The most widely used algorithm is the Chase-Lev deque, which supports non-blocking push and pop by the owner and blocking or non-blocking steals by thieves. Understanding its mechanics reveals why work stealing is so effective in GC, and where its limits lie.

A Chase-Lev deque is a circular array with two indices: a top and a bottom. The owner thread pushes and pops from the bottom (the end of the array), while thieves steal from the top (the beginning). The owner's operations are typically wait-free: they use a load of the top index, a store to the array, and an atomic increment of the bottom index. Thieves, on the other hand, must use compare-and-swap (CAS) to update the top index, because multiple thieves may attempt to steal simultaneously. This asymmetry is deliberate: the owner is the common case, and making its operations cheap is crucial for performance.

In a parallel GC, each GC thread runs a marking loop. When it needs a new object to scan, it pops from its own deque. If the deque is empty, it becomes a thief and attempts to steal from a randomly chosen victim. The steal operation reads the victim's top and bottom indices; if the deque is non-empty, it CASes the top index to claim the object at that position. If the CAS fails, the thief retries with a new victim or backs off. This process is repeated until all deques are empty and termination is detected.

The memory ordering requirements are subtle. The owner's push must ensure that the object reference is written to the array before the bottom index is incremented, so that a thief that sees the new bottom index also sees the object. This requires a release store on the bottom index. Conversely, a thief that successfully steals must ensure that it reads the object after acquiring the top index, requiring an acquire load. On x86, these are cheap (store-load fences are implicit for some operations, but not all), but on ARM or POWER, they require explicit fence instructions. The cost of these fences is one reason why work-stealing deques are carefully optimized in production collectors.

Load balancing in GC is not just about keeping threads busy; it is also about memory locality. The owner pops from the bottom (LIFO), which means it tends to process objects that are close together in the object graph. This depth-first traversal keeps the working set small and improves cache hit rates. Thieves, by contrast, steal from the top (FIFO), which means they take the oldest objects in the deque—those that are likely to be far from the owner's current working set. This separation of concerns is intentional: it minimizes contention on the deque and spreads work across threads without destroying locality.

However, stealing a single object at a time can be inefficient. Each steal involves atomic operations and cache-line transfers, which are expensive relative to the work of scanning one object. To amortize this cost, many collectors steal a chunk of the deque—say, half of the remaining objects. This reduces the number of steal operations but requires more complex synchronization, because the thief must atomically claim a range of indices. Some implementations use a 'steal half' heuristic, where the thief reads the top and bottom, computes the midpoint, and attempts to CAS the top to the midpoint. If successful, it takes all objects between the old top and the new top. This is a classic optimization in work-stealing schedulers like Cilk and Java's ForkJoinPool.

Termination detection is the final piece of the puzzle. How does the collector know when all marking work is done? A naive approach is to have a global atomic counter of active workers. Each thread increments the counter when it starts working and decrements it when it becomes idle. If the counter reaches zero, marking is complete. But this is racy: a thread might be about to push new work onto its deque while another thread sees the counter at zero. To avoid this, collectors use a two-phase termination protocol. First, each thread that finds its deque empty sets a flag indicating it is idle. Then, a designated thread (or all threads) checks if all flags are set and all deques are empty. If so, termination is declared. If not, the idle threads resume stealing. This protocol is essentially a distributed termination detection algorithm, and it must be carefully implemented to avoid false positives (declaring termination while work remains) and false negatives (spinning forever while work is available).

In practice, termination detection is often combined with a global 'work available' counter. When a thread pushes an object onto its deque, it increments a global counter; when it pops, it decrements. Thieves check the counter before attempting a steal. This reduces the number of failed steals but adds contention on the counter. A common optimization is to use a per-thread counter and only update the global counter when a thread's local counter crosses a threshold. This batching reduces atomic operations at the cost of slightly delayed termination detection.

The work-stealing deque is a microcosm of parallel GC design: it balances simplicity, scalability, and locality. Its success in collectors like G1, Shenandoah, and Go's GC is a testament to the power of decentralized scheduling. But it is not a silver bullet. When the object graph is highly unbalanced—for example, a few large arrays with millions of references—work stealing can still leave threads idle while one thread struggles with a massive subtree. In such cases, collectors may need to split large objects into smaller chunks or use a different traversal strategy. These are the kinds of edge cases that separate a research prototype from a production collector.

## Write Barriers: The Hidden Tax on Mutators

Write barriers are the silent workhorses of concurrent collection. They are snippets of code inserted by the compiler before every pointer store, and they ensure that the collector's tri-color invariant is not violated by mutator activity. While they are invisible to the programmer, their cost is real: they add instructions to the hot path of the application, consume memory bandwidth, and can inhibit compiler optimizations. Understanding the different types of write barriers and their trade-offs is essential for anyone designing or tuning a concurrent collector.

There are two fundamental approaches to write barriers: incremental update and snapshot-at-the-beginning (SATB). Incremental update, often implemented with card marking, is used in collectors like G1 and .NET's GC. The heap is divided into fixed-size cards (typically 512 bytes). When a mutator stores a reference into a card, the barrier marks that card as dirty in a card table. During the marking phase, the collector scans dirty cards to find cross-region references that might have been missed. The barrier itself is simple: it computes the card address from the object pointer, reads the current card value, and if it is not already dirty, writes a dirty value. This is a conditional barrier: it only writes if the card is clean. The condition is a load and a branch, which can be predicted well by modern CPUs, but it still adds overhead.

The advantage of card marking is that it is precise and cheap for writes that do not cross regions. If a mutator writes to an object in the same region, the barrier may be skipped entirely (if the collector uses a region-based design). This is why G1's write barrier is relatively fast: most writes are to the same region, and the barrier can be elided. However, the barrier must be executed for every pointer store, and in applications with many pointer stores (e.g., linked list manipulations, tree updates), the overhead can be significant. Measurements on Java workloads show that write barriers can consume 5–15% of total execution time, depending on the barrier complexity and the allocation rate.

SATB barriers take a different approach. Instead of tracking new references, they record old references that are about to be overwritten. When a mutator stores a new value into a field, the barrier reads the old value and pushes it onto a mark stack (or a thread-local buffer). This ensures that any object that was reachable at the start of marking remains reachable, even if the mutator removes the reference. SATB is used in Shenandoah and G1 (for its concurrent marking phase). The barrier is unconditional: it always reads the old value and enqueues it. This can be more expensive than card marking because it touches memory on every store, but it has the advantage of being simpler and not requiring a card table. The cost is mitigated by filtering: if the old value is null or already marked, the barrier can skip the enqueue. This filtering is often done with a quick check on the object's mark bit.

The choice between incremental update and SATB depends on the collector's design. Incremental update is more efficient for writes that are likely to create new references (e.g., adding to a collection), while SATB is better for writes that remove references (e.g., clearing a field). In practice, many collectors use a hybrid approach: G1 uses SATB for its concurrent marking and card marking for its remembered sets. The combination allows it to handle both new and old references efficiently.

The performance impact of write barriers extends beyond the barrier code itself. Compilers must insert barriers correctly, which can inhibit optimizations like store elimination, dead store elimination, and reordering. For example, a compiler cannot eliminate a redundant store if the barrier has side effects. It also cannot reorder stores across a barrier, which can reduce instruction-level parallelism. These secondary effects can be more damaging than the barrier's direct cost. To mitigate this, collectors and compilers use techniques like barrier elision (skipping the barrier when the collector is not running), barrier folding (combining multiple barriers into one), and hardware support (e.g., Intel's MPX or ARM's MTE). Some collectors use a 'barrier-free' approach during STW phases, where the collector has exclusive access to the heap.

Memory bandwidth is another hidden cost. Write barriers often touch the card table or mark stack, which may be in a different cache line than the object being modified. This causes additional cache misses and memory traffic. In a highly concurrent application, the card table can become a contention point, especially if many threads are writing to the same card. To reduce contention, collectors use per-thread card tables or striped card tables, where each thread writes to a different section of the table. This complicates the collector's scanning logic but improves scalability.

In summary, write barriers are a necessary evil for concurrent collection. They enable the collector to run alongside the mutator, but they impose a tax on every pointer store. The art of collector design lies in minimizing this tax without sacrificing correctness. This is why modern collectors invest heavily in barrier optimization: it is often the difference between a 5% throughput loss and a 20% one.

## Read Barriers and Concurrent Relocation

Read barriers are the counterpart to write barriers, but they are used for a different purpose: to support concurrent relocation (compaction). When the collector moves objects while the mutator is running, any reference that the mutator loads might point to the old location. A read barrier intercepts every load of an object reference and ensures that the mutator sees the correct, up-to-date address. Read barriers are more expensive than write barriers because loads are more frequent than stores, but they enable pause times that are orders of magnitude shorter.

There are two main techniques for implementing read barriers: colored pointers and Brooks pointers. Colored pointers, used in ZGC, embed metadata in the pointer itself. On 64-bit systems, only a few bits are needed for addressing, leaving the upper bits free for color bits. ZGC uses these bits to encode the object's state: marked, remapped, or relocated. When the mutator loads a reference, the load barrier checks the color bits. If the object has been relocated, the barrier loads the forwarding pointer from the old object's header, updates the reference (self-healing), and returns the new address. If the object has not been marked, the barrier marks it and returns the address. The barrier is a few instructions: a test, a conditional branch, and an atomic operation. On modern CPUs, this is fast enough to keep pause times under a millisecond.

Brooks pointers, used in Shenandoah, take a different approach. Each object has an extra field—the Brooks pointer—that points to the 'self' object. When an object is moved, the collector updates the Brooks pointer in the old copy to point to the new copy. The read barrier simply dereferences the Brooks pointer to get the actual object. This is a simple indirection, but it requires an extra word per object, which increases memory overhead. The barrier is unconditional: every load of an object reference must go through the Brooks pointer. This adds a memory load to every access, which can be costly. However, the barrier is simple and does not require complex bit manipulation. Shenandoah uses a combination of Brooks pointers and a load reference barrier to achieve concurrent compaction with pause times under 10 ms.

The cost of read barriers is a subject of ongoing debate. In ZGC, the load barrier is implemented with a few instructions, but it still adds overhead to every load. On a workload with many pointer-chasing operations (e.g., graph traversal), the overhead can be 10–20%. On the other hand, the benefit is that the collector can compact the heap without stopping the world, which reduces fragmentation and improves allocation performance. For latency-sensitive applications, this trade-off is often worth it.

Self-healing is a key optimization in both approaches. When a read barrier detects a stale reference, it updates the reference to point to the new location. This spreads the cost of updating references over time, avoiding a stop-the-world phase. It also ensures that subsequent loads of the same reference do not need to go through the barrier again (or at least, the barrier becomes a no-op). Self-healing is a form of lazy update: the collector does not need to traverse the entire heap to fix references; it lets the mutator do it on demand. This is a powerful technique that has enabled the sub-millisecond pauses of ZGC.

However, self-healing introduces its own challenges. The reference must be updated atomically to avoid races with other threads. In ZGC, the load barrier uses a compare-and-swap to update the reference. If another thread has already updated it, the CAS fails and the barrier retries. This is rare but must be handled correctly. Additionally, self-healing can cause the mutator to perform work that the collector would otherwise do, which can affect throughput. The collector must balance the cost of self-healing against the cost of a STW pause.

Another challenge is that read barriers must be inserted at every load of an object reference. This includes not only explicit loads in the source code but also implicit loads generated by the compiler, such as array accesses, field accesses, and virtual method calls. The compiler must be aware of the barrier and must not reorder loads across it. This can inhibit optimizations like common subexpression elimination and loop-invariant code motion. To mitigate this, collectors use techniques like barrier elision (skipping the barrier when the collector is not in a relocation phase) and barrier folding (combining multiple barriers into one). Some architectures provide hardware support for read barriers, such as ARM's MTE or Intel's MPX, but these are not yet widely used in production GCs.

In conclusion, read barriers are the enabler of concurrent compaction. They allow the collector to move objects without stopping the world, but they add overhead to every load. The choice between colored pointers and Brooks pointers depends on the collector's design goals: colored pointers have lower memory overhead but require complex bit manipulation; Brooks pointers are simpler but use more memory. Both approaches have been proven in production systems, and both represent the state of the art in low-latency garbage collection.

---

## Concurrent Compaction: The Art of Moving Objects Without Stopping the World

Concurrent marking identifies garbage, but it does not reclaim memory. Reclamation requires either sweeping—returning dead objects to free lists—or compaction—moving live objects to eliminate fragmentation. Sweeping is simpler and can be fully concurrent, but it leads to fragmentation and slower allocation over time. Compaction produces a dense heap, improves locality, and enables bump-pointer allocation, but it is fundamentally harder to parallelize and even harder to perform concurrently. The core difficulty is that moving an object changes its address, and every reference to that object must be updated. If the mutator is running, it may read a stale reference, write through a stale reference, or race with the collector's updates.

The standard solution is indirection. Instead of updating every reference eagerly, the collector installs a forwarding pointer in the old copy of the object. A read barrier intercepts loads and redirects them to the new copy. This is the essence of concurrent relocation: the collector moves objects, and the mutator self-heals references on demand. The forwarding pointer can be stored in the object header, in a separate side table, or encoded in the reference itself. Each choice has different costs.

Brooks pointers, used in Shenandoah, add a dedicated forwarding field to every object. The field initially points to the object itself. When the collector moves the object, it updates the old copy's Brooks pointer to point to the new copy. The read barrier is a single indirection: load the Brooks pointer, then use it as the object address. This is simple and uniform, but it costs one word per object, which can be significant for small objects. It also adds a dependent load to every object access, which hurts pointer-chasing workloads.

Colored pointers, used in ZGC, avoid per-object overhead by encoding state in the reference. On 64-bit platforms, the address space is large enough that the upper bits are unused. ZGC uses these bits to mark references as good, bad, or remapped. When a load barrier encounters a bad color, it looks up the forwarding pointer in a side table and updates the reference. The side table is only consulted during relocation, so the common case is a simple bit test. This keeps memory overhead low, but it requires careful handling of pointer compression, address space layout, and platforms with limited virtual address bits.

A third approach is the load reference barrier with a forwarding table. The collector maintains a mapping from old addresses to new addresses, and the read barrier performs a lookup. This is flexible but expensive, because the lookup may miss the cache. It is rarely used in production collectors except for specific phases.

Parallel compaction adds another dimension. Even during a stop-the-world phase, moving objects in parallel requires coordination. The heap is partitioned into chunks, and each GC thread is responsible for moving objects within its chunks. The first pass computes new addresses, typically by scanning the heap and assigning each live object a destination. The second pass updates references, and the third pass copies objects. These passes can be parallelized, but the update phase must ensure that no thread reads a stale reference while another thread is updating it. This is usually handled by a global phase transition: all threads finish computing addresses before any thread updates references. The phase transition is a synchronization point, but it is short.

Concurrent compaction is harder because the mutator can access objects at any time. The collector must ensure that the mutator never sees a partially moved object. This is achieved by making the move atomic from the mutator's perspective: either the object is at the old address, or it is at the new address, and the read barrier always returns a valid address. The collector uses a per-object lock or a CAS on the forwarding pointer to coordinate. If the mutator tries to access an object that is being moved, the read barrier waits or helps complete the move. This is a form of helping: the mutator may perform the copy if the collector has not finished. Helping reduces the latency of the read barrier and ensures progress even if the collector thread is descheduled.

The memory ordering requirements for concurrent compaction are strict. The collector must write the new copy before publishing the forwarding pointer. The mutator must read the forwarding pointer before accessing the object. This requires a release store by the collector and an acquire load by the mutator. On weak memory models, these fences are not free. They can be a significant source of overhead, especially on many-core systems where cache-line transfers are expensive.

## Remembered Sets and the Machinery of Cross-Region References

Generational and region-based collectors partition the heap into logical areas. A young generation collects frequently and cheaply; an old generation collects rarely. A region-based collector like G1 divides the heap into equal-sized regions and collects the most garbage-rich regions first. In both cases, the collector must track references from old regions to young regions, or from one region to another. These cross-region references are stored in remembered sets.

A remembered set is a data structure that records the locations of interesting references. The simplest form is a card table: the heap is divided into cards, and a bit per card indicates whether the card may contain a cross-region reference. When a mutator stores a reference, the write barrier marks the card as dirty. During collection, the collector scans dirty cards to find the actual references. Card tables are compact and fast to update, but they are imprecise: a dirty card may contain no cross-region references, or it may contain many. The collector must scan the entire card, which can be wasteful.

Refinement is the process of converting dirty cards into precise remembered sets. A concurrent refinement thread scans dirty cards, extracts the references, and adds them to per-region remembered sets. The mutator can also refine cards inline, but this is expensive. Instead, collectors use a queue of dirty cards that refinement threads process in the background. The queue must be thread-safe and must not lose updates. This is another source of synchronization overhead.

The remembered set itself can be a hash table, a sorted array, or a bitmap. Hash tables are flexible but have poor locality. Sorted arrays are cache-friendly but require sorting. Bitmaps are compact but only work if the region size is small. G1 uses a combination of per-region remembered sets and a global card table. Shenandoah uses a connection matrix: a bitmap per region that records which other regions have references to it. This is memory-intensive but allows fast iteration.

The cost of remembered sets is a major factor in the throughput of generational collectors. If the remembered set is too large, the collector spends more time scanning it than collecting garbage. If it is too small, the collector misses references and crashes. Tuning the card size, the refinement threshold, and the remembered set representation is a delicate balancing act.

## Large Objects, Weak References, and Finalizers

Large objects break the assumptions of most collectors. They do not fit in a single region, they are expensive to copy, and they can cause fragmentation. Collectors handle them in a dedicated large object space (LOS) or humongous region. In G1, objects larger than half a region are allocated as humongous objects and are never moved. In ZGC, large objects are allocated in a separate space and are relocated only if necessary. The trade-off is between fragmentation and relocation cost. Moving a multi-megabyte array is expensive, but leaving it in place can fragment the heap.

Weak references, soft references, and phantom references add another layer of complexity. A weak reference does not keep its referent alive. The collector must clear weak references to dead objects, but only after it has determined that the object is truly unreachable. This requires a second pass over weak references after marking, and it must be done atomically with respect to the mutator. If the mutator reads a weak reference while the collector is clearing it, it must see either the old value or null, never a dangling pointer. This is usually handled by a read barrier or by stopping the world briefly for weak reference processing.

Finalizers and cleaners are even trickier. A finalizer is code that runs before an object is reclaimed. The object must be kept alive until the finalizer runs, which means the collector cannot reclaim it immediately. This creates a queue of finalizable objects that must be processed by a separate thread. The queue can grow without bound if finalizers are slow, leading to memory leaks. Modern collectors discourage finalizers in favor of cleaners or phantom references, which give the programmer more control.

## Pacing, Adaptive Heuristics, and the Feedback Loop

A concurrent collector is a real-time system. It must complete its work before the heap fills up, or the mutator will stall. The pacer is the component that decides when to start a collection cycle and how much CPU to dedicate to it. A good pacer balances the cost of GC against the cost of allocation stalls. If it starts too early, it wastes CPU. If it starts too late, the mutator stalls.

The pacer monitors the allocation rate, the heap size, and the live set size. It predicts the time until the heap is exhausted and schedules a collection cycle to finish before then. This is a feedback control problem: the pacer adjusts the GC duty cycle—the fraction of CPU time spent in GC—to keep the heap within bounds. Go's GC uses a pacer that targets a heap goal based on the live set and a CPU utilization target. G1 uses a pause-time goal and adjusts the young generation size to meet it. ZGC uses a similar approach but with a focus on allocation stalls.

The pacer must also handle variations in workload. A sudden burst of allocation can outpace the collector, forcing a STW pause. To avoid this, collectors use allocation stalls: when the heap is nearly full, the mutator is blocked until the collector frees memory. Stalls are a last resort, but they are sometimes unavoidable. The pacer tries to minimize their frequency and duration.

## Memory Models, Fences, and the Hardware Contract

Every concurrent collector relies on a memory model. The memory model defines what orderings are guaranteed between loads and stores. On x86, the memory model is relatively strong: loads are not reordered with loads, stores are not reordered with stores, and stores are not reordered with later loads. But stores can be reordered with earlier loads. On ARM and POWER, the model is weaker: almost any reordering is allowed unless a fence is used. This matters for GC because the collector and mutator communicate through shared memory.

Consider the write barrier. When the mutator stores a reference, it must ensure that the store is visible to the collector before the collector reads the card table. This requires a release fence. When the collector reads the card table, it must ensure that it sees the mutator's store, which requires an acquire fence. On x86, these fences are often implicit, but on ARM they are explicit instructions. The cost of these fences is one reason why GC performance varies across architectures.

False sharing is another hardware-level concern. GC data structures like mark bitmaps, card tables, and work-stealing deques are shared among threads. If two threads modify adjacent words on the same cache line, the line ping-pongs between cores. This can destroy scalability. Collectors avoid false sharing by padding data structures to cache-line boundaries and by using per-thread data structures that are only periodically merged.

## Future Directions: Heterogeneous Cores, Persistent Memory, and Hardware Acceleration

The future of parallel GC will be shaped by hardware trends. Heterogeneous cores—performance cores and efficiency cores—are already common in mobile and desktop processors. A GC that treats all cores equally will waste energy or underutilize performance cores. Future collectors may need to be aware of core types and schedule work accordingly. Work stealing can be adapted to prefer performance cores for latency-sensitive phases and efficiency cores for background refinement.

Persistent memory (PMEM) introduces new challenges. PMEM is byte-addressable and survives power cycles, but it has different performance characteristics than DRAM. Writes are more expensive, and cache-line flushes are required for durability. A GC for PMEM must consider crash consistency: if the collector is interrupted, the heap must be recoverable. This may require logging or copy-on-write techniques. It also changes the cost model for barriers: a write barrier that flushes to PMEM is much more expensive than one that only writes to DRAM.

Hardware acceleration is another avenue. ARM's Memory Tagging Extension (MTE) can detect use-after-free and buffer overflows, but it can also be used to implement GC barriers in hardware. Intel's Memory Protection Extensions (MPX) and CHERI capabilities offer similar possibilities. If the hardware can perform the barrier check, the software overhead disappears. However, these features are not yet ubiquitous, and they require compiler and runtime support.

Finally, the trend toward larger heaps and more cores will continue. Collectors will need to scale to thousands of cores and terabytes of memory. This will require new algorithms for termination detection, load balancing, and memory reclamation. The tri-color abstraction and work stealing are likely to remain, but their implementations will evolve. The cost of stop-the-world pauses will continue to fall, but it will never reach zero. The engineering challenge is to make the remaining pauses predictable and bounded, so that applications can meet their latency goals.

## The Anatomy of a Stop-the-World Pause

Even the most concurrent collector cannot eliminate stop-the-world pauses entirely. There are moments when the collector must bring all mutator threads to a halt: to scan thread stacks and registers for roots, to finalize a marking phase, to process weak references, or to perform a critical phase transition. Understanding where the time in a STW pause goes is essential for diagnosing latency outliers and for designing collectors that meet strict pause-time goals.

A STW pause begins with a safepoint request. The collector sets a flag indicating that a safepoint is needed. Mutator threads are expected to check this flag at safepoint polls—compiler-inserted checks at method returns, loop back-edges, and allocation sites. When a thread sees the flag, it voluntarily suspends itself and reports that it has reached a safepoint. The time from the request to the last thread reaching a safepoint is the safepoint latency. This latency is often the dominant component of a short pause, especially if a thread is executing a long-running loop without safepoint polls or is blocked in a native call. Collectors mitigate this by inserting polls more frequently, but that adds overhead to the mutator. Some systems use page-fault-based safepoints or signals to interrupt threads that do not poll, but these techniques are platform-specific and can be expensive.

Once all threads are stopped, the collector performs its work. In a parallel collector, this work is divided among GC threads. The first step is root scanning: each mutator thread's stack and registers are scanned to find references into the heap. Stacks can be large, and scanning them in parallel requires care because the collector must not miss a reference that is being moved or updated. In practice, root scanning is often parallelized by assigning each thread's stack to a different GC thread. The cost is proportional to the total stack size and the number of roots. For applications with deep recursion or many threads, root scanning can take several milliseconds.

After roots are scanned, the collector may perform a marking phase or a compaction phase. If the pause is a young collection, the collector scans the remembered set to find references from old regions to young regions. If the pause is a full collection, the collector may trace the entire heap. The duration of these phases depends on the live set size, the number of references, and the efficiency of the mark stack and work-stealing scheduler. Parallelism reduces wall-clock time, but the tail of the phase—when only a few objects remain—is inherently sequential. This tail latency is a key reason why pause times do not scale linearly with core count.

Finally, the collector performs cleanup: updating references, freeing memory, and resuming threads. The resume operation is usually fast, but it can be delayed by the operating system's scheduler if GC threads have been descheduled. In summary, a STW pause is not a monolithic event; it is a sequence of phases, each with its own cost profile. Optimizing pause times requires optimizing all of them, not just the marking algorithm.

## Safepoints: The Hidden Synchronization Points

Safepoints are the mechanism by which a collector stops the world. They are invisible to the programmer but have a profound impact on pause times and throughput. A safepoint is a point in the program where a thread can be safely paused because its state is known and its references can be enumerated. The collector cannot simply stop a thread at an arbitrary instruction; it must wait until the thread reaches a safepoint poll.

The design of safepoint polling involves a trade-off. Polls must be frequent enough to keep safepoint latency low, but they must be cheap enough not to degrade mutator performance. A typical poll is a load of a global flag and a conditional branch. On modern CPUs, this is a few cycles and is well-predicted. However, in tight loops, even a few cycles per iteration can add up. Compilers use techniques like loop unrolling and poll placement to minimize overhead. Some collectors use a memory page that is protected when a safepoint is requested; any thread that accesses the page faults and is suspended. This eliminates polling overhead but requires operating system support and can be slower to initiate.

Safepoint latency is the time between the safepoint request and the last thread reaching a safepoint. It is influenced by several factors:

- **Thread state**: A thread that is running in a tight loop with no polls will delay the safepoint. A thread that is blocked in a system call may not reach a safepoint until the call returns. Collectors often treat threads in native code as being at a safepoint, but they must ensure that the thread does not hold references that need to be scanned.
- **Scheduling**: If a thread is descheduled by the operating system, it cannot reach a safepoint until it is rescheduled. This can cause unbounded safepoint latency. Some collectors use a timeout and then force the thread to a safepoint using a signal or a page fault.
- **Compiler optimizations**: Aggressive optimizations can move or eliminate safepoint polls. For example, a loop that has been unrolled may have fewer polls, increasing latency. Compilers must balance optimization with safepoint responsiveness.

Once all threads are at a safepoint, the collector can proceed. But the collector must also ensure that no thread is in the middle of a write barrier or a read barrier that could violate the tri-color invariant. This is usually guaranteed by the safepoint protocol: a thread reaches a safepoint only at a point where it is not holding any GC-related locks and its state is consistent. The collector may need to wait for in-flight barrier operations to complete, which adds a small synchronization cost.

Safepoints are also used for other VM operations, such as deoptimization, class loading, and thread dumps. This means that GC pauses compete with other safepoint operations. A well-designed runtime prioritizes GC safepoints and minimizes the time spent in other operations. In practice, safepoint latency is often the largest component of short pauses, and reducing it requires careful engineering of both the compiler and the runtime.

## Mark Stack Management and Overflow

The mark stack is the data structure that holds grey objects during marking. In a parallel collector, each GC thread has its own mark stack, and work stealing moves objects between stacks. The mark stack is a critical resource: if it overflows, the collector must either allocate more space or switch to a fallback strategy. Overflow handling is a common source of complexity and bugs in parallel collectors.

A mark stack can be implemented as a contiguous array of object references. The thread pushes references onto the top and pops them for scanning. The array has a fixed capacity, chosen to balance memory overhead and the frequency of overflow. If the stack is full, the collector can:

- **Grow the stack**: Allocate a larger array and copy the contents. This is simple but can be expensive if it happens frequently. It also requires synchronization if multiple threads share the stack, which they usually do not.
- **Overflow to a global stack**: Push the object onto a shared overflow list. This list is protected by a lock or a lock-free data structure. The collector processes the overflow list when the local stack is empty. This adds contention but avoids the cost of copying.
- **Use a mark bitmap as a fallback**: Instead of pushing objects, the collector can set a bit in a mark bitmap and scan the heap later. This is slower but uses less memory.
- **Abort and restart**: In some collectors, an overflow triggers a stop-the-world pause to complete marking with a simpler algorithm. This is a last resort.

The choice of overflow strategy affects both pause times and throughput. A global overflow stack can become a bottleneck if many threads overflow simultaneously. A mark bitmap fallback increases the time to complete marking but avoids synchronization. In practice, collectors use a combination: a small local stack with a global overflow list, and a mark bitmap for objects that are too large to push.

Large objects—such as arrays with millions of elements—are a special case. Pushing a large object onto the mark stack is cheap, but scanning its references can take a long time. If a thread scans a large object, it may become a straggler while other threads finish their work. To mitigate this, collectors can split large objects into chunks and push each chunk as a separate task. This allows work stealing to distribute the scanning of a single large object across multiple threads. The chunks are usually defined by index ranges, and the collector must ensure that each chunk is scanned exactly once. This is a form of parallel traversal that requires careful synchronization on the object's mark bits.

Mark stack overflow also interacts with the write barrier. If the write barrier pushes an object onto the mark stack and the stack is full, the barrier must handle the overflow. This can happen in the middle of a mutator operation, so the barrier cannot simply block. Instead, it may push the object onto a thread-local overflow buffer that is flushed later, or it may set a flag that causes the collector to rescan the object. The design of the barrier's overflow path is critical for correctness and performance.

## Parallel Sweeping and Free List Management

Marking identifies live objects, but reclamation requires sweeping or compaction. Sweeping is the process of iterating over the heap and returning unmarked objects to the allocator. In a parallel collector, sweeping is parallelized by partitioning the heap into chunks and assigning chunks to threads. Each thread scans its chunk, identifies free objects, and adds them to free lists. The challenge is to do this without introducing contention on the free lists.

A free list is a linked list of free memory blocks. When the mutator allocates, it pops a block from the appropriate free list. In a parallel collector, there may be per-thread free lists, per-size-class free lists, or a global free list. Per-thread free lists reduce contention but can lead to fragmentation: one thread may have many free blocks while another has none. Collectors use periodic rebalancing or work stealing to move free blocks between threads.

Sweeping can be concurrent with the mutator, but it must be careful not to free an object that is still reachable. In a concurrent sweeping collector, the sweep phase runs after marking and uses the mark bitmap to identify free objects. The mutator can continue allocating from free lists while sweeping is in progress. To avoid races, the collector must ensure that a free object is not allocated until sweeping has finished with it. This is usually handled by a phase transition: sweeping marks objects as free, and allocation only uses free lists that have been fully swept.

Lazy sweeping is an optimization where the collector does not sweep the entire heap at once. Instead, it sweeps regions on demand as the mutator allocates. This spreads the cost of sweeping over time and reduces pause times. However, it requires the collector to maintain a list of unswept regions and to sweep them before allocation. Lazy sweeping is used in G1 and other region-based collectors.

Coalescing is another concern. When adjacent free blocks are discovered, they should be merged into a larger block to reduce fragmentation. Coalescing requires checking the boundaries of each free block, which can be expensive. Some collectors use a segregated free list, where blocks of different sizes are kept in separate lists, and coalescing is only performed within a size class. This reduces fragmentation but does not eliminate it.

## Allocation Paths, TLABs, and the Mutator Interface

The allocation path is the hot path of any managed runtime. It must be fast, because applications allocate frequently. In a parallel GC, the allocation path must also interact with the collector: it must request new memory when the current allocation buffer is exhausted, and it must update the collector's state (e.g., the allocation rate) for pacing.

A thread-local allocation buffer (TLAB) is a contiguous chunk of memory reserved for a single thread. The thread allocates from its TLAB using a bump pointer: a simple increment of a pointer. When the TLAB is full, the thread requests a new TLAB from the collector. TLABs eliminate synchronization on the allocation path because each thread has its own buffer. They also improve locality because objects allocated together are close together. The size of a TLAB is chosen to balance memory waste (if a TLAB is too large, the unused tail is wasted) and allocation frequency (if a TLAB is too small, the thread requests new buffers too often).

The slow path of allocation occurs when a TLAB is exhausted. The thread must acquire a new TLAB, which may involve locking a global allocator or participating in a GC cycle. If the heap is full, the thread may trigger a GC or stall until the collector frees memory. The slow path is also where the collector can enforce pacing: it can delay the allocation to give the collector time to finish. This is a form of backpressure that prevents the mutator from outrunning the collector.

In a concurrent collector, allocation can happen during marking or relocation. The collector must ensure that newly allocated objects are correctly colored. Typically, new objects are allocated black or grey, depending on the collector's invariant. In a SATB collector, new objects are usually allocated black because they are reachable from the mutator's roots. In an incremental-update collector, new objects may be allocated white and then marked by the write barrier. The choice affects the write barrier's behavior and the collector's correctness.

TLABs also interact with compaction. If the collector moves objects, it must update the TLABs of mutator threads. This is usually done by invalidating the TLAB and forcing the thread to allocate a new one. The old TLAB's objects are either moved or left in place. This adds a small synchronization cost to the compaction phase.

## Barrier Elision and Adaptive Techniques

Write and read barriers are expensive, so collectors try to elide them whenever possible. Barrier elision is the process of removing a barrier when the collector can prove that it is not needed. For example, during a stop-the-world phase, the mutator is not running, so barriers are unnecessary. The compiler can generate two versions of a method: one with barriers for concurrent execution, and one without for STW execution. The runtime patches the code when the collector enters a STW phase. This technique is used in some JVMs and can significantly reduce pause times because the STW phase runs faster without barriers.

Another form of elision is based on the object's region or generation. In a generational collector, a write to a young object does not need a barrier because the young generation is collected frequently and the collector will scan all young objects anyway. A write to an old object may need a barrier if it points to a young object. The compiler can sometimes prove that a reference is to a young object and elide the barrier. This requires type information and escape analysis.

Adaptive barriers are barriers that change their behavior based on the collector's state. For example, a barrier might check a global flag indicating whether the collector is in a marking phase. If not, the barrier is a no-op. This adds a load and a branch to every store, but the branch is highly predictable. The advantage is that the barrier can be disabled during phases when it is not needed, reducing overhead. Some collectors use a combination of phase-based elision and adaptive barriers to minimize the cost.

Hardware support for barriers is an emerging area. ARM's Memory Tagging Extension (MTE) can be used to implement read barriers in hardware: the hardware checks a tag on every load and can be configured to trap to the runtime. This eliminates the software overhead of the read barrier but requires the runtime to handle the trap. Intel's Memory Protection Extensions (MPX) and CHERI capabilities offer similar possibilities. If these features become widely available, they could fundamentally change the cost model of concurrent collection.

## Measuring and Tuning GC Performance

GC performance is measured along several axes: pause time, throughput, memory overhead, and allocation rate. Pause time is the duration of STW events. Throughput is the fraction of CPU time spent in the application rather than GC. Memory overhead is the extra memory required by the collector (e.g., mark bitmaps, forwarding pointers, remembered sets). Allocation rate is the speed at which the application allocates, which drives GC frequency.

To measure these metrics, collectors provide logging and instrumentation. For example, the JVM's unified logging framework can log GC events with timestamps, pause durations, heap sizes, and cause. Go's runtime exposes GODEBUG=gctrace=1, which prints a line per GC cycle with timing and heap information. These logs are essential for diagnosing performance problems.

Tuning a collector involves adjusting parameters such as heap size, young generation size, region size, and the number of GC threads. The optimal settings depend on the workload. A latency-sensitive service may prefer a small heap and frequent young collections to keep pause times low. A batch processing job may prefer a large heap and infrequent full collections to maximize throughput. Modern collectors often include adaptive heuristics that adjust these parameters automatically, but manual tuning is still common in production.

A common mistake is to focus solely on average pause time. The tail of the pause-time distribution—the 99th or 99.9th percentile—is often more important for latency-sensitive applications. A collector that has a 1 ms average pause but a 100 ms tail will still cause timeouts. Reducing tail latency requires addressing safepoint latency, mark stack overflow, and work-stealing imbalance. These are the hard problems in GC engineering, and they are where the next advances will be made.
