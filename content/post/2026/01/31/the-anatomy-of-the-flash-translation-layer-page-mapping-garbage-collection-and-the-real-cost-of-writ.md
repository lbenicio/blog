---
title: "The Anatomy of the Flash Translation Layer: Page Mapping, Garbage Collection, and the Real Cost of Write Amplification"
description: "A systems-level tour of the firmware inside an SSD: how NAND's erase-before-write constraint forces address translation, why garbage collection multiplies host writes into flash writes, and how the idealized 1 + 1/OP write-amplification model explains real device behavior."
date: "2026-01-31"
author: "Leonardo Benicio"
tags: ["storage","ssd","nand-flash","flash-translation-layer","write-amplification","systems-design","garbage-collection"]
categories: ["Systems","Storage"]
draft: false
cover: "https://cdn.lbenicio.dev/static/images/blog/the-anatomy-of-the-flash-translation-layer-page-mapping-garbage-collection-and-the-real-cost-of-writ-2026-01-31.jpg"
coverAlt: "Isometric technical diagram of an SSD: a grid of NAND flash blocks subdivided into page stripes, with amber-highlighted valid pages being relocated from a partially invalidated block into a fresh block while the source block is erased, connected by parallel bus lines to a central controller chip and a dense DRAM mapping-table grid."
---

A `write(2)` of 4 KiB to a file on a modern laptop looks, from the application's point of view, like an overwrite. The bytes that were at that offset are gone; new bytes are there. The block device backing the file system presents exactly this abstraction: a linear array of 512-byte or 4 KiB logical blocks, each independently addressable and independently rewritable, any number of times.

The NAND flash inside that laptop cannot do this. It cannot overwrite a single byte, it cannot rewrite a page in place, and it cannot do either of those things an unbounded number of times. The abstraction the host depends on is manufactured entirely in firmware running on a small embedded controller with a few hundred megabytes to a few gigabytes of DRAM. That firmware is the flash translation layer, and it is the most consequential piece of software in the storage stack that most engineers never look at.

The FTL is worth understanding for the same reason a database's storage engine is worth understanding: it determines the cost model. Two SSDs with identical NAND packages, identical PCIe lanes, and identical advertised sequential bandwidth can differ by an order of magnitude in random-write throughput, tail latency, and service life. The difference is not the flash. It is the policy.

This article builds that policy from the physics upward. We start with what NAND can and cannot do, derive why those constraints force a log-structured design with an indirection table, and then work through how garbage collection turns host writes into a multiple of flash writes. The resulting write-amplification formula — idealized, but surprisingly predictive — explains why over-provisioning is the knob that matters most, and why two drives with the same silicon behave nothing alike.

## NAND flash, from the cell up

### Charge storage and the threshold-voltage window

A NAND memory cell is a field-effect transistor with a charge storage layer between the control gate and the channel — historically a polysilicon floating gate, and in essentially all modern 3D NAND a silicon nitride charge trap layer. Electrons pushed into that layer shift the transistor's threshold voltage. The controller reads a cell by applying a reference voltage to the control gate and observing whether the transistor conducts.

Two facts about this mechanism drive everything else. First, the shift is analog: the amount of stored charge determines the threshold voltage continuously. Second, the charge is not perfectly trapped: it leaks, it shifts under the influence of neighboring cells, and the dielectric through which it is pushed degrades a little each time it is pushed.

To store more than one bit per cell, the controller partitions the threshold-voltage range into 2^n windows for n bits. SLC uses two windows, MLC four, TLC eight, QLC sixteen. Each additional bit halves the spacing between adjacent windows and therefore shrinks the noise margin. The consequences are not subtle:

- **Programming takes longer.** Writing a cell to one of sixteen levels requires a sequence of program-and-verify pulses, each nudging the threshold voltage and then reading it back. More levels means more pulses, more verify steps, and tighter convergence criteria.
- **Error correction gets more expensive.** SLC and early MLC could be managed with BCH codes. TLC and QLC generally require LDPC, often with soft-decision decoding that reads the cell at multiple reference voltages to produce reliability information rather than a hard bit.
- **Endurance drops.** Nominal program/erase cycle ratings span roughly from the tens of thousands for SLC down to the low hundreds for the worst QLC, with TLC typically in the low thousands. These numbers are vendor- and generation-dependent and have moved in both directions as process technology changed, but the ordering has been stable for a decade.
- **Retention gets worse.** Narrower windows mean a given amount of charge leakage crosses a decision boundary sooner. Retention is also strongly temperature-dependent, which is why a drive left powered off in a hot car is a different reliability proposition than one in a data center.

### The physical hierarchy: dies, planes, blocks, pages

Flash is organized hierarchically, and the hierarchy is not an implementation detail — it is the shape of the problem.

A **page** is the unit of read and program. Modern TLC and QLC pages are typically 4 KiB to 16 KiB of user data, plus a spare area holding metadata and ECC parity. You can read a page. You can program a page. You cannot program it a second time without erasing first.

A **block** is the unit of erase, typically 128 to over a thousand pages — several megabytes. Erasing is a bulk operation that drives the whole block's cells back to the erased state. It is also the operation that damages the oxide, and it is slow: milliseconds, not microseconds.

A **plane** is a group of blocks that can be programmed and read concurrently, with separate page buffers and sense amplifiers. A **die** contains multiple planes. A **package** contains multiple dies. Dies on the same channel share a bus and cannot transfer data simultaneously, so the controller interleaves commands across channels and dies to keep the bus busy.

That hierarchy is the controller's only source of parallelism. A single die can only do one thing at a time per plane, and the bus is shared. Reaching the multi-gigabyte-per-second numbers on a drive's label requires keeping many dies busy simultaneously — which in turn requires a stream of writes that can be spread across them. Sequential writes do this naturally. Random 4 KiB writes scattered over a terabyte of address space do not.

### The three operations and their costs

It is worth fixing orders of magnitude, with the caveat that these vary by generation, vendor, and operating point:

- **Page read:** tens of microseconds of array access, plus transfer time over the channel. Array access dominates.
- **Page program:** hundreds of microseconds for TLC and QLC, faster for SLC. Programming is slower than reading because it is a closed-loop process — pulse, verify, repeat — while reading is a single comparison.
- **Block erase:** single-digit milliseconds.

Compare program and erase against read and a structural fact emerges: writes are expensive, erases are very expensive, and both are coarse-grained. A 4 KiB host write is, at the flash level, a page program. But the space that page occupies cannot be reclaimed until its entire block is erased, and erasing requires relocating every still-valid page in that block first.

There is a second granularity mismatch that bites in the other direction. If the host writes fewer bytes than a full flash page — a 512-byte sector write, say — the FTL cannot simply program a page, because that would leave the remainder of the page in an undefined state. It must either buffer the partial write until more data arrives for the same page, or perform a read-modify-write: read the current page, merge in the new bytes, and program a fresh page elsewhere. The buffering approach is what drives the need for a volatile write cache and for careful power-loss handling; the read-modify-write approach burns a page program and a page read for 512 bytes of host data. This is the mechanical reason unaligned small writes are so much worse than aligned ones, and why write caches in operating systems and databases exist at all.

### The four ways flash fails

A production FTL is largely a machine for managing four degradation mechanisms.

**Endurance wear.** Each program/erase cycle traps charge in the dielectric and creates interface states, raising the variance of the threshold-voltage distribution. After enough cycles the windows overlap and no amount of ECC recovers the data. This is a hard limit, and it is consumed by *every* program and erase the device performs — including the ones the host never asked for.

**Retention loss.** Stored charge leaks over time. The rate depends on temperature and on how much the cell has been cycled. Drives periodically refresh data by reading and rewriting it, which is itself a source of background write traffic.

**Read disturb.** Reading a page requires applying pass voltages to the wordlines of the other pages in the same block, which is enough to shift their threshold voltages slightly. A block read millions of times without being erased accumulates errors even though nothing wrote to it. FTLs track per-block read counts and relocate blocks that cross a threshold.

**Program disturb.** Programming a page affects cells sharing wordlines and bitlines with it. This is why programming order within a block matters and why the FTL cannot treat pages as fully independent.

There is a fifth, non-physical failure mode that shapes the design just as much: **power loss**. The FTL's mapping table is state. If it exists only in DRAM, a power failure loses the location of every page on the device. Persisting it is expensive; not persisting it is fatal. Every FTL design is, in part, a negotiation with this fact.

## The FTL's job description

With the constraints in hand, the FTL's responsibilities can be stated precisely.

**Address translation.** Maintain a mapping from logical block addresses — the linear space the host sees — to physical pages. Because pages cannot be overwritten in place, an update writes a new physical page and changes the mapping. The old physical page becomes garbage.

**Garbage collection.** Reclaim space by erasing blocks. Because a block contains a mix of valid and invalid pages, this requires reading the valid pages, writing them elsewhere, and then erasing the block.

**Wear leveling.** Distribute program/erase cycles evenly across blocks so no block reaches its endurance limit while others are nearly fresh. This requires moving data the host did not ask to move.

**Bad block management.** Track blocks that failed in the factory and blocks that have failed in the field, and retire them from the free pool.

**Power-loss recovery.** Ensure that after an arbitrary power cut, the device can reconstruct a consistent mapping. Typically this means journaling mapping updates or periodically checkpointing the table, with the checkpoint written to a location the controller can find without any prior state.

**Error correction and read management.** Run ECC on every read, retry with adjusted reference voltages when hard decoding fails, and track which blocks are accumulating errors fastest so that they can be retired or refreshed before they become unreadable.

Two observations about this list. First, three of the six responsibilities — garbage collection, wear leveling, and retention refresh — generate flash writes the host never issued. Those writes consume bandwidth, add latency, and burn endurance. Quantifying them is the central analytical problem in SSD design. Second, the FTL is doing all of this with a DRAM budget that is a small fraction of the device's capacity, which is the constraint that makes address translation the hardest part of the whole design.

That last point is where we pick up next. The size of the mapping table is the FTL's central tension, and the schemes invented to relieve it — block-level mapping, hybrid log-block mapping, and demand paging of the table itself — define the generations of SSD architecture and explain why the same NAND can behave so differently depending on the firmware wrapped around it.

## The mapping table is the whole problem

### How big is a page map?

Start with arithmetic. A 1 TB drive with 4 KiB pages holds 2^28 pages. A mapping entry must be able to name a physical page, which takes 28 bits, so a 32-bit entry is the natural unit, and in practice entries carry a few extra bits for flags and versioning. At 4 bytes per entry, the table is 2^30 bytes — one gibibyte.

That is 0.1% of the capacity it describes, which sounds trivial until it is priced. NAND is roughly one to two orders of magnitude cheaper per bit than DRAM, so a gibibyte of DRAM is not a rounding error in the bill of materials; on a cost-optimized drive it is one of the largest single components. It is also volatile, which means it needs power-loss protection, and it must be populated at boot, which means the table has to be recoverable from flash before the drive can serve a single read.

The table size scales linearly with capacity and inversely with mapping granularity. Doubling the drive doubles the table. Doubling the mapping unit to 8 KiB halves it. Every mapping scheme in the history of flash is an attempt to shrink the table without giving up the ability to update small units — and each one pays for the shrinkage somewhere else.

### Block mapping: a tiny table and a terrible cost

The cheapest table maps logical blocks to physical blocks and leaves the offset within the block untouched. If a block holds 512 pages, the table shrinks by a factor of 512: about 2 MiB for a terabyte. That fits in a small DRAM, or even in on-chip SRAM.

The cost appears the moment the host overwrites anything smaller than a block. Logical page 5 of logical block 7 must land in physical page 5 of some physical block — that is the invariant the scheme maintains. If physical block 300 currently holds logical block 7, page 5 of it is already occupied by the old version, and it cannot be programmed again. So the FTL writes the new page 5 into a *different* block, and to preserve the offset invariant it must copy the other 511 pages of logical block 7 alongside it. One 4 KiB host write becomes 512 page programs.

Block mapping is viable only when the host writes whole blocks sequentially, in which case every write is a full-block write and nothing needs copying. That describes some embedded and read-mostly workloads. It does not describe a file system.

### Hybrid log-block mapping

The compromise that dominated for years keeps block mapping for the bulk of the device but reserves a small pool of *log blocks* that are written page by page. A write to logical block 7 goes into a log block, page by page, with no copying. When the log block fills, the FTL merges it with the corresponding data block: read the data block, read the log block, write a fresh data block containing the newest version of each page, and erase the two old blocks.

The merge cost depends on how much of the data block is still valid. If the host wrote the whole logical block, the merge is a straight copy and costs nothing extra. If the host wrote one page, the merge copies 511 pages to save one. The scheme degrades gracefully from sequential to random, which is what a general-purpose device needs, but the degradation is still severe, and the log block pool is a scarce resource that needs its own replacement policy. A log block that has absorbed scattered writes to many different logical blocks is expensive to merge; one that has absorbed a run of sequential writes is cheap. Choosing which log block to merge, and when, is a scheduling problem with real consequences for tail latency.

### Page mapping and the price of flexibility

Full page mapping abandons the offset invariant. Every logical page maps independently to any physical page. An overwrite writes a new physical page wherever there is free space and updates one table entry. No copying, no merge, no log blocks. The old page is simply garbage.

The price is the gibibyte table, and the fact that it must be durable. Two techniques make that affordable.

The first is that a page's logical identity does not have to live only in DRAM. Each page's spare area can record the logical address it belongs to. The table can then be rebuilt by scanning the device — but scanning a terabyte at a few gigabytes per second takes minutes, which is not an acceptable boot time for a laptop.

The second technique fixes that: checkpoint the table periodically to a known flash location and journal the updates that follow. On power-up, load the last checkpoint and replay the journal. The checkpoint is large and slow, so it is written rarely; the journal is small and written often. The FTL is now maintaining a write-ahead log for its own metadata, with the same trade-offs a database faces — checkpoint frequency versus recovery time, journal size versus write cost, and the need for the journal itself to be written atomically enough to survive a power cut mid-update.

### Demand paging the table

Even a gibibyte is too much for a cheap drive, so many FTLs keep only a *cache* of the mapping table in DRAM and store the full table on flash, paging entries in on demand. This works because real workloads have locality: a hot working set of a few gigabytes touches a small fraction of the table, and the cache hit rate stays high.

It fails when the workload does not. A random write stream spread over the whole address space touches table entries uniformly, the cache misses constantly, and every miss costs a table page read plus, eventually, a table page write. The mapping table becomes a second workload competing with the host's, and its write amplification adds to the total. This is the tension stated earlier, now made concrete: the table wants to be small, and every scheme that makes it small makes updates more expensive. Page mapping is the right answer for general-purpose workloads, and the rest of this article assumes it.

## Garbage collection: where host writes multiply

### Reclaiming a block

Under page mapping, a host write consumes one free page. Free pages come from erased blocks, and a block can be erased only when none of its pages are valid. In a drive that has been running for a while, every block is a mixture: some pages hold the current version of their logical address, some hold stale versions that were overwritten elsewhere.

To erase such a block, the FTL must first relocate its valid pages. It reads each valid page, writes it to a new location, updates the mapping, and then erases the block. Those relocation writes are flash writes the host never issued. They are the tax, and they are why a drive that advertises 500 MB/s of sequential write can absorb far less than 500 MB/s of host write traffic once it is full.

Define the *valid fraction* u of a block as the fraction of its pages that are current. A block with u = 1 has nothing to reclaim — erasing it would destroy live data. A block with u = 0 is pure garbage and can be erased for free. Real blocks sit in between, and where they sit is determined by the workload and by how much spare capacity the drive has.

### Deriving write amplification from over-provisioning

The steady-state analysis is short. Let the device hold N physical pages and expose C of them to the host, so the spare fraction is OP = (N − C)/C. When the host has filled its visible capacity, the device holds C valid pages and N − C invalid ones, so the average valid fraction is u = C/N = 1/(1 + OP).

Now suppose the host writes one page. It consumes one free page. To keep the free pool from draining, garbage collection must free one page of space. Reclaiming a block of P pages frees P(1 − u) pages of net space at a cost of u·P relocation writes. So the number of relocation writes needed per page of net space freed is u·P / (P(1 − u)) = u/(1 − u).

Total flash writes per host write is therefore

```
WA = 1 + u/(1 − u) = 1/(1 − u) = 1 + 1/OP
```

The last step substitutes u = 1/(1 + OP). The formula is worth reading twice: in this model, write amplification depends on over-provisioning and on nothing else — not on the number of channels, not on the NAND generation, not on the controller's clock speed. It is a property of how much spare space the drive reserves.

A table makes the consequences concrete:

| OP (spare / user) | u at full capacity | Idealized WA |
| --- | --- | --- |
| 7% | 0.935 | 15.3 |
| 14% | 0.877 | 8.1 |
| 28% | 0.781 | 4.6 |
| 50% | 0.667 | 3.0 |
| 100% | 0.500 | 2.0 |

The table explains a great deal of product segmentation. A consumer drive with 7% over-provisioning and a full address space pays more than fifteen flash writes per host write in the worst case; an enterprise drive with 28% pays under five. The enterprise drive holds less capacity for the same NAND, and that is the entire point. It is also why a drive's advertised endurance in drive-writes-per-day is not a property of its NAND alone: the same NAND in a drive with twice the spare area can absorb roughly twice the host writes before wearing out, because each host write costs fewer flash writes.

### Why the model is pessimistic

The derivation assumes garbage collection picks a victim block at random, so the expected valid fraction is the device average u. Real FTLs pick the block with the *fewest* valid pages, which is strictly better. It also assumes the host writes uniformly at random over the whole address space, so every block looks statistically identical. Real workloads concentrate writes in a hot region, leaving cold blocks nearly full of valid data and hot blocks nearly empty — and greedy victim selection exploits exactly that.

Both assumptions push the estimate upward. The formula is an upper bound for a uniformly random workload on a full drive, and real drives beat it. But it is the right *shape*: it captures the fact that write amplification is governed by how much invalid space the collector can find, which is governed by how much spare capacity exists and how much locality the workload offers. A drive that is half empty behaves like a drive with enormous OP; a drive that is 95% full behaves like a drive with almost none. The formula also makes clear why over-provisioning is the knob that matters most: it is the only term in the expression.

### The other terms in the sum

The formula accounts for one source of extra writes. A production drive has several.

**Mapping table writes.** Every relocation updates a mapping entry, and if the table is demand-paged, those updates can trigger table page writes that garbage collection must later relocate. The term is small when the table is DRAM-resident and can be large when it is not.

**Wear leveling.** Static wear leveling moves data that has not changed in order to spread erase cycles onto underused blocks. The traffic is proportional to how unevenly the host's write pattern would otherwise wear the device, and it is why a drive that stores a static read-only dataset still consumes endurance slowly over time.

**Refresh and read-disturb relocation.** Blocks that accumulate errors from retention loss, or from being read many times, must be rewritten even though nothing overwrote them. A drive serving a read-heavy workload can spend a surprising fraction of its background bandwidth on this.

**Partial-page writes.** A host write smaller than a flash page forces either buffering or a read-modify-write, and the latter costs a page read plus a page program for a fraction of a page of data.

These add to the garbage collection term rather than replacing it. In a drive under sustained random write, garbage collection usually dominates, which is why the idealized formula predicts real behavior as well as it does.

### The SSD cliff

There is a practical consequence that shows up in every benchmark. A fresh drive with terabytes of free space has blocks that are almost entirely invalid, so garbage collection is nearly free and write amplification is close to 1. As the drive fills, the valid fraction rises, the collector must copy more to free the same space, and write amplification climbs toward the formula's value.

The visible symptom is that a drive at 50% full and the same drive at 95% full are different products. Sustained random write throughput can fall by an order of magnitude, and latency grows a long tail as host writes queue behind garbage collection that must run inline. The drive has not degraded. It has simply run out of the slack that made the cheap case cheap.

The FTL's response to this is to control *where* writes go, so that the collector always has a block with few valid pages to reclaim — separating hot data from cold, steering sequential streams into their own blocks, and keeping the valid fraction of the blocks it chooses low. That is a placement problem, and it is where the next layer of the design lives.

## Placement: the FTL as a data classifier

The idealized write-amplification formula assumed a uniformly random workload, and real FTLs beat it by exploiting locality. But exploiting locality requires *knowing* which data is hot and which is cold. The FTL sees only a stream of logical block addresses and write sizes. It has no semantic information about files, directories, or database tables. Everything it knows about hotness must be inferred from the access pattern itself.

The simplest inference is recency. A logical page that was written recently is likely to be written again soon. The FTL can maintain a small history of recent writes and use it to classify incoming writes as hot or cold. Hot writes go into a small pool of blocks that are expected to become mostly invalid quickly; cold writes go into blocks that are expected to remain valid for a long time. When garbage collection runs, it prefers to reclaim hot blocks, because they have low valid fractions and are cheap to clean. Cold blocks are left alone as long as possible.

This is essentially a generational garbage collector, and it faces the same problems: how to promote data from hot to cold, how to avoid premature promotion, and how to handle the fact that hotness changes over time. A file that was written once and never touched again is cold from the start, but the FTL only learns that after observing no further writes for a while. A file that is rewritten every second is hot, but the FTL must not fill its hot pool with data that will never be rewritten again.

The cost of misclassification is asymmetric. If a cold page is placed in a hot block, it will be relocated repeatedly as that block is garbage collected, wasting writes. If a hot page is placed in a cold block, it will become invalid quickly, but the block will not be reclaimed until it is selected for collection, which may be a long time — meanwhile the invalid space is stranded. The FTL is trading off write amplification against space amplification, and the optimal point depends on the workload.

### Host hints and multi-stream SSDs

Because inference is imperfect, there is an obvious alternative: let the host tell the drive what it knows. The NVMe specification includes a *streams* directive that allows the host to tag writes with a stream identifier. The drive can then place writes from different streams into different blocks, keeping, say, a database's redo log separate from its data files. The host has semantic knowledge the drive lacks, and the drive has physical knowledge the host lacks; streams are a channel for the host to share its half.

Streams have been slow to appear in consumer devices, but they are common in enterprise SSDs and in some data-center deployments. The benefit is largest when the host's streams correspond to genuinely different lifetimes. A stream of overwrites to a small region will produce blocks that are almost entirely invalid; a stream of append-only writes will produce blocks that are almost entirely valid. Separating them lets the FTL garbage collect the first without touching the second, driving write amplification toward 1 for the append stream and toward the formula for the overwrite stream.

The difficulty is that the host must actually use the feature, and must use it correctly. A misconfigured stream — tagging everything with the same identifier, or tagging data with the wrong lifetime — can make things worse than no streams at all, because the FTL loses the ability to correct the host's mistakes. This is a recurring theme in storage: the interface between host and device is a negotiation, and every hint is also a constraint.

## Garbage collection scheduling and the latency tail

Write amplification is a throughput problem. Garbage collection scheduling is a latency problem, and in many deployments latency is the harder constraint.

A garbage collection operation is not instantaneous. It involves reading the valid pages of a victim block, writing them elsewhere, updating the mapping table, and erasing the block. On a TLC drive, reading a few hundred pages and writing them can take tens of milliseconds. If the FTL performs this work inline — that is, if it blocks host writes until space is available — then a host write that arrives during a collection cycle waits. If several collections are needed to free enough space, the wait can be hundreds of milliseconds.

The alternative is background garbage collection: the FTL performs collection during idle periods, or interleaved with host I/O at a low priority, so that free space is replenished before it runs out. This works well when the host's write rate is below the drive's steady-state capability and the drive has enough spare capacity to absorb bursts. It fails when the host's write rate is high enough that background collection cannot keep up. Then the FTL must fall back to inline collection, and latency spikes.

The transition between the two regimes is sharp, and it is the source of the familiar pattern in SSD benchmarks: a drive sustains high throughput for a while, then throughput collapses and latency explodes as the free pool drains. The exact point of collapse depends on over-provisioning, on the workload's locality, and on the FTL's scheduling policy. A drive with generous over-provisioning can run background collection almost indefinitely; a drive with none will hit the wall almost immediately under sustained random writes.

Enterprise SSDs manage this with explicit quality-of-service mechanisms. They may reserve a portion of the drive's bandwidth for garbage collection, or they may prioritize host I/O and let collection lag, accepting higher write amplification in exchange for consistent latency. Some drives expose a *latency monitor* that the host can use to detect when the drive is struggling. The goal is not to eliminate the tail but to bound it, so that a database's commit latency does not depend on whether a garbage collection cycle happened to start at the wrong moment.

There is a deeper tension here. Garbage collection is most efficient when it can run in large batches, amortizing the cost of block selection and mapping updates. But large batches create long pauses. The FTL must decide how much work to do per collection cycle, and how aggressively to preempt host I/O. A policy that minimizes write amplification may maximize latency; a policy that minimizes latency may waste endurance. There is no single optimum, which is why SSD firmware is tuned per product segment.

## TRIM and the value of knowing what is dead

Everything so far has assumed the FTL knows which pages are valid. Under page mapping, validity is determined by the mapping table: a physical page is valid if the table entry for its logical address points to it. When the host overwrites a logical page, the old physical page becomes invalid automatically, because the table entry now points elsewhere.

But what happens when the host *deletes* a file? The file system marks the blocks as free in its own metadata, but it may not write anything to those blocks. From the FTL's perspective, the logical addresses still hold the last data written to them. The physical pages are still valid, and garbage collection will preserve them, copying them from block to block as if they mattered. The drive is spending endurance to preserve data the host has already forgotten.

The TRIM command — or, in NVMe, the Dataset Management command — solves this. The host tells the drive which logical block addresses are no longer in use. The FTL can then invalidate the corresponding mapping entries, marking the physical pages as garbage. The next garbage collection cycle will reclaim them, and the write amplification of the delete is zero. Without TRIM, deleting a large file can actually *increase* write amplification, because the now-dead pages continue to be relocated.

TRIM is not free. It generates a stream of commands that the FTL must process, and on some drives it can cause latency spikes if issued in large batches. It also requires the host to be honest: a buggy TRIM implementation that discards blocks still in use will corrupt data. But for any workload that deletes data — which is to say, almost every workload — TRIM is the difference between a drive that respects the host's intent and one that does not.

Modern file systems issue TRIM in the background, often batched to avoid overwhelming the drive. Some SSDs support *deterministic read after TRIM*, meaning that a read to a trimmed address returns zeros or an error rather than stale data. This is a security feature as much as a performance one, and it is one of the few cases where the storage stack's behavior is visible to the application.

## SLC caching and the tiered write path

Most consumer TLC and QLC drives are not purely TLC or QLC. They operate a portion of their NAND in SLC mode, using it as a write cache. Host writes land in the SLC cache, which is fast and has high endurance, and are later migrated to TLC or QLC storage in the background. The result is a drive that behaves like an SLC drive for short bursts and like a TLC drive for sustained writes.

The write amplification implications are subtle. Writing to SLC cache costs one program per host write, but the subsequent migration to TLC costs another program, plus the garbage collection that reclaims the SLC blocks. If the SLC cache is large enough to absorb a burst and the migration is efficient, the net write amplification can be lower than writing directly to TLC, because the migration can be done in large sequential chunks that minimize garbage collection overhead. If the cache is too small, or if the host writes faster than the migration can drain it, the drive falls back to direct-to-TLC writes, and performance collapses.

The size of the SLC cache is a firmware decision, and it is often dynamic: the drive may shrink the cache as it fills, or expand it when idle. This is why a nearly empty drive can sustain much higher write throughput than the same drive when full. The cache is not just a performance optimization; it is a buffer against write amplification, and its effectiveness depends on the host's write pattern.

There is a cost, of course. SLC mode stores one bit per cell, so using a portion of the NAND as SLC cache reduces the drive's usable capacity. The drive's advertised capacity is the TLC capacity, and the SLC cache is carved out of the over-provisioned space or from the TLC capacity itself. This is another place where the drive's behavior is not obvious from its specifications: two drives with the same capacity and the same NAND may have very different SLC cache sizes, and therefore very different sustained write performance.

## Endurance, DWPD, and the economics of over-provisioning

The idealized write-amplification formula connects directly to endurance. If a drive's NAND can withstand E program/erase cycles per block, and the drive has N blocks, the total number of host writes the drive can absorb is roughly N * E / WA. Since WA = 1 + 1/OP, increasing OP reduces WA and increases endurance, but it also reduces capacity. The vendor's job is to pick the point on that curve that matches the product's intended workload.

This is why drive endurance is specified in drive-writes-per-day (DWPD) or terabytes-written (TBW). A 1 TB drive rated for 1 DWPD can absorb 1 TB of host writes per day for five years, which is about 1.8 PB total. If its NAND is rated for 3000 P/E cycles and it has 1.28 TB of physical NAND (28% OP), the total flash writes it can absorb is 1.28 TB * 3000 = 3.84 PB. With WA = 4.6, the host writes it can absorb is 3.84 / 4.6 = 0.83 PB, which is less than the 1.8 PB rating. The discrepancy means the vendor is either assuming a lower WA (due to workload locality) or a higher P/E rating. In practice, both are true: real workloads are not uniformly random, and modern NAND often exceeds its nominal rating.

The economics are stark. NAND is the most expensive component in an SSD, and over-provisioning is NAND capacity that cannot be sold. A drive with 50% OP has 33% less capacity than a drive with the same NAND and no OP. The vendor must decide whether the endurance and performance benefits justify the lost revenue. For consumer drives, the answer is usually no: consumers care about capacity, and they rarely write enough to wear out a drive. For enterprise drives, the answer is yes: a data center will happily pay for endurance and predictable latency.

This is the real cost of write amplification. It is not just a performance number; it is a tax on capacity, endurance, and cost. The FTL's job is to minimize that tax, and the idealized formula is the yardstick against which its success is measured.

## Mapping table persistence: the metadata write path

The mapping table is the FTL's most valuable state, and it is also the hardest state to keep durable. Under page mapping, every host write changes one or more mapping entries. If those changes live only in DRAM, a power failure loses the location of every page the drive has ever written. The device would still hold the data physically, but no logical address would point to it. Recovering by scanning the entire NAND is possible in principle, because each page's spare area can carry its logical address, but a full scan of a multi-terabyte drive takes minutes. No consumer or enterprise product can boot that slowly.

The standard solution is a write-ahead log for metadata. The FTL treats mapping updates as a stream of small records, each containing a logical page number, a physical page number, a sequence number, and a checksum. These records are appended to a dedicated set of flash blocks, the metadata journal. When the journal fills, or when the drive has been idle, the FTL writes a checkpoint: a complete snapshot of the mapping table to another set of blocks. After the checkpoint is safely written, the journal can be recycled.

Recovery is then a two-step process. First, load the most recent valid checkpoint. Second, replay the journal entries that followed it, applying each mapping update in sequence order. The checksums detect torn writes, and the sequence numbers allow the FTL to discard entries that were written but not committed. The result is a mapping table consistent with the last durable state of the device, reconstructed without scanning the data area.

The cost of this mechanism is not zero. Journal writes are flash writes the host did not request. Checkpoint writes are large and infrequent, but they consume endurance and can create latency spikes if they compete with host I/O. The FTL must schedule checkpoints carefully: too often, and the drive spends its bandwidth writing snapshots; too rarely, and the journal grows large, recovery takes longer, and the risk of losing recent updates increases. The journal itself must be written to blocks that are managed specially, because the FTL cannot rely on its own mapping table to find the journal after a power loss. This is a bootstrapping problem: the location of the journal must be fixed or discoverable through a separate, simpler mechanism, often a small area of known-good blocks that the controller can read before any mapping is available.

Some FTLs avoid a full checkpoint by maintaining the mapping table in a log-structured form on flash, similar to how the data area is managed. Each mapping update is appended to a metadata log, and the table is reconstructed by replaying the log from the beginning. This eliminates the large checkpoint write but makes recovery time proportional to the log length, which forces periodic compaction of the log itself. The compaction is another source of background writes, and it must be scheduled so that it does not interfere with host traffic.

Demand paging adds another layer. If the mapping table is too large for DRAM, the FTL keeps a cache of recently used entries and stores the rest on flash. A host read or write that misses in the cache triggers a metadata read to fetch the relevant table page. Under a random workload with poor cache locality, these metadata reads can become a significant fraction of all flash reads, and the metadata writes generated by cache eviction become part of the write amplification. The FTL is now running a second memory hierarchy, with its own page faults and eviction policies, on top of the NAND hierarchy. The performance of the drive depends on the interaction between the two.

## Read amplification and the read path

Write amplification gets most of the attention because it consumes endurance, but read amplification matters for latency and for the drive's ability to sustain mixed workloads. A host read of one logical page should ideally translate to one physical page read. Several mechanisms can make it more than that.

The first is a mapping table miss. If the entry for the logical page is not in DRAM, the FTL must read the relevant table page from flash before it can issue the data read. That is an extra flash read, and it may be followed by a write if the cache must evict a dirty entry. On a DRAM-less drive, the table cache is small and misses are frequent, so every host read can cost two or more flash reads. This is why DRAM-less SSDs, despite their cost advantage, often have higher read latency and lower random read throughput than drives with a full DRAM cache.

The second is error correction. NAND reads are not perfectly reliable. The controller applies error-correcting codes to every page read, and if hard-decision decoding fails, it may retry with different reference voltages. Each retry is another read of the same page, with the cell thresholds shifted to better separate the levels. Soft-decision LDPC decoding reads the page multiple times at different reference voltages to produce reliability information, then runs a more expensive decoder. A page that requires several retries and a soft-decision decode can take an order of magnitude longer than a clean read. The FTL tracks read retry statistics per block and can retire or refresh blocks that are accumulating errors, but the retries themselves are read amplification at the physical level.

The third is read disturb. Reading a page requires applying pass voltages to the wordlines of other pages in the same block. These voltages are below the programming threshold, but they are not zero, and they shift the threshold voltages of the unread cells slightly. After enough reads, the accumulated shift can cause errors in pages that were never written. The FTL maintains a read count per block and relocates the block's valid pages when the count crosses a threshold. The relocation writes are write amplification, and the reads of the valid pages are read amplification. A read-heavy workload on a drive with a small block size can spend a surprising amount of background bandwidth on read-disturb management.

The fourth is read-modify-write for partial-page writes. When the host writes fewer bytes than a full flash page, the FTL may need to read the existing page, merge the new bytes, and program a new page. That read is part of the write path, but it consumes read bandwidth and adds latency to the write. If the host writes many small, unaligned blocks, the read-modify-write cost can dominate. Buffering in DRAM can avoid it by accumulating writes until a full page is available, but the buffer must be protected against power loss, which brings back the journaling problem.

Read amplification is harder to measure than write amplification because most drives do not expose a separate counter for physical reads caused by metadata or retries. The host sees only the logical read latency. When that latency has a long tail, the cause may be a mapping table miss, a read retry, a read-disturb relocation, or a garbage collection cycle that happens to be running concurrently. Disentangling these requires either vendor-specific telemetry or controlled experiments that vary one factor at a time.

## How the host shapes the FTL's behavior

The FTL sees a stream of commands, not a workload. Its ability to optimize depends on what the host gives it: the size of each write, the alignment, the queue depth, and the ordering. These are not fixed properties of the application. They are consequences of the file system, the block layer, and the storage interface.

Queue depth is the most direct lever. A single-threaded application issuing one 4 KiB write at a time gives the FTL a queue depth of one. The FTL cannot coalesce that write with any other, because no other write is in flight. It cannot reorder it for better flash utilization, because there is nothing to reorder. The write lands in a free page, the mapping table is updated, and the drive waits for the next command. If the application issues writes from many threads, or uses asynchronous I/O, the queue depth rises. The FTL can then merge adjacent logical blocks into a single flash page program, schedule writes across multiple dies to hide program latency, and choose placement based on the collective pattern rather than a single command. This is why the same drive can show dramatically different random-write throughput depending on the benchmark's queue depth, and why database benchmarks that use many concurrent connections often look better than single-threaded file copies.

Alignment is the second lever. A write that is aligned to the flash page size and a multiple of it can be programmed directly. A write that is smaller, or that crosses a page boundary, forces the FTL to either buffer or read-modify-write. Modern file systems and databases generally try to align writes to 4 KiB, but not all do, and some workloads generate 512-byte writes that are particularly expensive. The FTL can hide some of this cost with a write cache, but the cache has finite capacity and must eventually be flushed.

The third lever is sequentiality. The FTL detects runs of consecutive logical addresses and can place them into dedicated blocks that are written sequentially. Sequential blocks have high valid fractions while they are being filled, and when they are eventually garbage collected, they can be reclaimed in large, efficient batches. Random writes, by contrast, scatter across many blocks and leave every block with a mixture of valid and invalid pages. The FTL can infer sequentiality from the address stream, but it is much easier if the host explicitly separates streams. NVMe streams and Zoned Namespaces are attempts to give the host a way to communicate this information. Without them, the FTL must guess, and its guesses are only as good as the workload's regularity.

The fourth lever is write ordering and durability. The host can issue flushes and FUA (force unit access) commands that require the drive to commit data to non-volatile media before acknowledging. These commands constrain the FTL's freedom to buffer and reorder. A flush forces the write cache to drain, which may trigger a burst of flash programs and a temporary drop in throughput. FUA writes bypass the cache entirely, forcing the FTL to program each one individually. A workload that uses many FUA writes will see much lower performance than one that relies on the file system's ordering guarantees, because the FTL cannot amortize the cost of programming across multiple commands. This is a direct trade-off between durability and throughput, and it is visible in the performance of databases that use different fsync policies.

## Measuring write amplification in practice

Write amplification is easy to define and surprisingly difficult to measure accurately. The definition is simple: total flash writes divided by host writes. The numerator includes host data, garbage collection relocations, wear leveling moves, metadata updates, and refresh writes. The denominator is the number of bytes the host asked to write, as counted at the block layer or in the application.

Some drives expose enough telemetry to compute this directly. SMART attributes such as Data Units Written and NAND Writes, when both are present and correctly defined, give the two numbers. The ratio is the drive's lifetime write amplification, averaged over all workloads the drive has ever seen. That average is not necessarily the write amplification of the current workload, because the drive's history is baked into the counters. A drive that spent its first year serving sequential writes and its second year serving random writes will show a blended number that describes neither.

To measure write amplification for a specific workload, the drive must be preconditioned into a steady state that matches the workload. Preconditioning means writing enough data to fill the drive's spare area and bring garbage collection into equilibrium. A fresh drive has enormous effective over-provisioning because most of its blocks are empty, so its write amplification is close to 1. A benchmark run on a fresh drive will report a number that is far too optimistic. The standard approach, used by the SNIA Solid State Storage Performance Test Specification, is to write the drive sequentially until it is full, then write randomly until the measured write amplification stabilizes. Only then does the workload of interest begin.

Even with preconditioning, the measurement is noisy. Garbage collection is bursty. A drive may accumulate invalid pages for seconds or minutes and then reclaim a large batch, producing a spike in flash writes that is not representative of the steady state. Averaging over a long enough interval smooths this, but the interval must be long relative to the garbage collection cycle. The cycle length depends on the workload, the drive's over-provisioning, and the FTL's scheduling policy, so there is no universal answer.

Read amplification is even harder to measure. Few drives report physical read counts separately from logical read counts, and those that do may not separate metadata reads from data reads. An experimenter can infer read amplification by measuring latency under controlled conditions, but latency is affected by queueing, error correction, and background activity. The most reliable approach is to use a drive with detailed telemetry, or to build a custom testbed with a flash controller that can count every operation. For most practitioners, the practical takeaway is simpler: write amplification is the dominant cost, it can be estimated from over-provisioning and workload locality, and it can be measured directly on drives that expose the right counters. Read amplification is a latency problem, and it is best managed by ensuring the mapping table fits in DRAM and by keeping the drive's error rates low.

## Zoned namespaces and the host's new role

The idealized write-amplification formula assumed the drive manages the entire address space and performs garbage collection on its own. Zoned Namespaces (ZNS) change that contract. In a ZNS SSD, the host-visible address space is divided into zones, and each zone must be written sequentially. The host cannot overwrite a logical block within a zone; it must write the next block in order. When a zone is full, the host can reset it, which tells the drive to erase the zone's physical blocks.

The effect on write amplification is dramatic. Because each zone is written sequentially, the drive never needs to garbage collect within a zone. The host's writes land in order, filling blocks completely before moving to the next. When the host resets a zone, the entire zone is invalidated at once, and the drive can erase its blocks without relocating any valid pages. In the ideal case, write amplification for host data is 1: every host write is programmed once, and every erase is triggered explicitly by the host. The drive still needs to manage metadata, wear leveling, and bad blocks, but the dominant source of write amplification — relocation of valid pages during garbage collection — is eliminated.

The cost is shifted to the host. The file system or application must now manage zones, deciding when to reset them and how to place data. This is a significant change. Traditional file systems assume they can overwrite any block at any time. Making them zone-aware requires either a new file system, such as a log-structured file system designed for ZNS, or a translation layer in the host that emulates random writes on top of zones. The latter gives back some of the write amplification, because the host must now perform its own garbage collection, but it can do so with more semantic knowledge than the drive has. A host-side translation layer knows which blocks belong to which file, which are metadata, and which are cold. It can make placement decisions that the drive could only guess at.

ZNS is not a universal win. For workloads that are already sequential, or that can be made sequential, it reduces write amplification and improves endurance and latency predictability. For workloads that are inherently random and cannot be restructured, the host-side translation layer may be more complex and less efficient than the drive's firmware. The interface is also still evolving, and support in operating systems and applications is uneven. But ZNS represents a fundamental shift in the division of labor: instead of asking the drive to hide the NAND's constraints, it exposes those constraints to the host and lets the host optimize around them. The result can be a drive with much lower write amplification and much more predictable performance, at the cost of a more complex host stack.

## The real cost: a worked example

Put the pieces together with numbers. Consider a 1 TB drive with 28% over-provisioning, so the physical NAND capacity is 1.28 TB. Assume the NAND is rated for 3000 program/erase cycles per block. The total erase capacity of the device is 1.28 TB multiplied by 3000, or 3.84 PB of flash writes, where a flash write is one page program and the erase capacity is expressed as the total bytes that can be programmed before every block has been erased 3000 times.

Now run a workload of 1 TB of uniformly random 4 KiB host writes on a full drive. The idealized write amplification is 1 + 1/OP = 1 + 1/0.28 = 4.57. So the host's 1 TB of writes becomes 4.57 TB of flash writes. That consumes 4.57 TB divided by 3.84 PB, or about 0.12% of the drive's total endurance. A single terabyte of random writes is not enough to wear out the drive; it would take roughly 840 TB of host writes at this write amplification to reach the NAND's rated limit. That is 840 drive writes, or about 0.46 drive writes per day over five years.

Now change the workload to 1.8 PB of host writes, which is 1 drive write per day for five years on a 1 TB drive. At write amplification 4.57, that is 8.23 PB of flash writes, which exceeds the 3.84 PB erase capacity. The drive would wear out in less than half the rated period. To support 1 DWPD for five years, the drive needs either more endurance, more over-provisioning, or a lower write amplification. If the over-provisioning is increased to 50%, the idealized write amplification drops to 3.0, and the flash writes for 1.8 PB become 5.4 PB — still above 3.84 PB. At 100% over-provisioning, write amplification is 2.0, and the flash writes become 3.6 PB, just under the limit. The drive now has 2 TB of physical NAND for 1 TB of user capacity, which is a very expensive way to achieve 1 DWPD.

This is why enterprise drives use higher-endurance NAND, more over-provisioning, and workload-specific tuning. It is also why the idealized formula is a worst case: real workloads have locality, so the effective write amplification is lower than the formula predicts. A workload that writes sequentially, or that concentrates writes in a hot region, will see much less relocation. A drive with a large SLC cache can absorb bursts at write amplification near 1 and migrate them to TLC in efficient sequential chunks. The formula tells you the ceiling, and the ceiling is reached only when the workload is maximally hostile: uniformly random writes across the entire address space, with no idle time for background garbage collection.

The real cost of write amplification is therefore not a single number. It is a curve that depends on the workload, the over-provisioning, the FTL's placement policy, and the host's willingness to communicate what it knows. A drive that is well matched to its workload can operate near the low end of the curve, preserving endurance and delivering consistent latency. A drive that is mismatched can burn through its endurance and collapse under load. The FTL is the mechanism that mediates this match, and the idealized formula is the yardstick that tells you how much room for improvement remains.

## The FTL as a resource manager

Step back and the FTL looks less like a translation table and more like an operating system for the NAND. It schedules programs and erases across dies and channels. It manages a hierarchy of storage, from the DRAM mapping cache to the SLC write cache to the TLC or QLC main store. It runs a garbage collector with a victim selection policy and a scheduling policy. It maintains a write-ahead log for its own metadata and recovers from power failures. It enforces wear leveling and tracks bad blocks. It responds to host hints, or infers them when the host provides none.

Every one of these responsibilities consumes resources. The mapping table consumes DRAM and flash bandwidth. The journal consumes flash writes. Garbage collection consumes flash writes and latency. Wear leveling consumes endurance. The FTL's job is to allocate these costs so that the drive meets its performance, endurance, and reliability targets for the workloads it was designed to serve. There is no single optimal design, because the targets differ. A consumer drive optimizes for burst performance and low cost per gigabyte. An enterprise drive optimizes for sustained random write throughput, predictable latency, and high endurance. A data-center drive may optimize for read-heavy workloads and power efficiency. The same NAND can be wrapped in different FTLs and become a different product.

Understanding the FTL is therefore not just an exercise in storage internals. It is a way to reason about why storage performance is variable, why endurance ratings are workload-dependent, and why the host's behavior matters as much as the device's specifications. The abstractions that the block layer provides — a linear array of rewritable blocks — are a fiction maintained by the FTL. The cost of maintaining that fiction is write amplification, and the FTL's success is measured by how close it can keep that cost to the physical minimum.
