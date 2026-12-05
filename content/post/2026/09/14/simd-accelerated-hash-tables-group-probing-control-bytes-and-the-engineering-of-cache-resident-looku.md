---
title: "SIMD-Accelerated Hash Tables: Group Probing, Control Bytes, and the Engineering of Cache-Resident Lookups"
description: "A deep dive into the design of SIMD-accelerated open-addressing hash tables: how control-byte metadata, group probing, and bitmask iteration turn a hash lookup into a handful of cache-line-resident operations, and what trade-offs that design imposes on iteration order, pointer stability, deletion, and concurrency."
date: "2026-09-14"
author: "Leonardo Benicio"
tags: ["hash tables","SIMD","data structures","cache locality","performance engineering","open addressing","systems programming"]
categories: ["Computer Science","Software Engineering","Systems Design"]
draft: false
cover: "https://cdn.lbenicio.dev/static/images/blog/simd-accelerated-hash-tables-group-probing-control-bytes-and-the-engineering-of-cache-resident-looku-2026-09-14.jpg"
coverAlt: "An isometric diagram of a SIMD hash table showing a row of slots with separate control-byte and payload cells, a vectorized comparison band sweeping across sixteen control bytes, a faint cache-line grid overlay, and a stylized memory hierarchy receding into the background."
---

# SIMD-Accelerated Hash Tables: Group Probing, Control Bytes, and the Engineering of Cache-Resident Lookups

## Introduction: The Hash Table Is a Memory-Hierarchy Problem

Most discussions of hash tables begin with the abstract model: a universe of keys, a hash function mapping keys to buckets, and a collision resolution policy. That model is useful for reasoning about expected probe counts and amortized complexity, but it is a poor guide to how a hash table actually behaves on a modern processor. The reason is that the abstract model charges one unit of cost per memory access, while real hardware charges wildly different costs depending on whether the access hits L1, L2, the last-level cache, or DRAM. A design that performs three L1-resident accesses can be dramatically faster than one that performs one DRAM access, even though the abstract model says the opposite.

The practical consequence is that the dominant cost in a hash table is almost never the hash function and almost never the arithmetic of index computation. It is memory latency and memory bandwidth: the cost of fetching the bucket array from cache, the cost of following pointers to separately allocated nodes, and the cost of comparing keys whose bytes live in yet another cache line. Every serious high-performance hash table design is, at bottom, an attempt to reduce the number and unpredictability of cache misses per operation.

This article examines one family of designs that has become dominant in systems programming over the last decade: open-addressing hash tables that use SIMD instructions to probe several slots at once. The canonical example is the "Swiss table" layout popularized by Abseil's `flat_hash_map` and `flat_hash_set`, and reflected in variants such as F14 (used in Folly) and the newer `boost::unordered_flat_map`. The central trick is deceptively simple: store a one-byte control value alongside each slot, and use a vectorized byte comparison to test sixteen control bytes in a single instruction. That single idea reshapes almost every other design decision in the table, from deletion semantics to iteration order to the API contract you can offer.

The goal here is not to present a single "best" hash table. It is to make the design space legible, to explain why each choice exists, and to be explicit about the trade-offs that come with it. Along the way we will build a cost model, review the relevant open-addressing background, and then walk through the mechanics of group probing in enough detail that you could implement a simplified version yourself.

### What We Assume

We assume a 64-bit machine with a conventional cache hierarchy: 64-byte cache lines, L1 latency on the order of a few cycles, and DRAM latency two to three orders of magnitude larger. We assume SIMD registers of at least 128 bits (SSE2 on x86-64, NEON on AArch64), with wider registers (256-bit AVX2, 512-bit AVX-512) available on some targets. We assume the reader is comfortable with open addressing, load factors, and the notion of a hash function with good avalanche properties.

We do not assume any particular benchmark numbers. Where we make performance claims, they are qualitative and follow from the cost model; we avoid citing specific throughput figures because those depend heavily on key type, load factor, key distribution, and microarchitecture, and are easy to misrepresent.

### Why This Topic Matters Now

SIMD-accelerated hash tables are no longer a curiosity. They are the default associative container in several large codebases, and the reason is not that they are theoretically superior but that they are empirically faster on workloads that matter: string-keyed lookups in compilers, symbol tables, routing tables, query planners, and serialization frameworks. Understanding *why* they are faster is useful even if you never write one, because the same reasoning — reduce cache misses, batch comparisons, keep metadata dense — applies to many other data structures.

## A Cost Model for Hash Table Operations

Before comparing designs, it helps to have a cost model that reflects reality better than "one operation per memory access." We will use a simple three-tier model.

**Tier 1 — register and L1-resident work.** Arithmetic, comparisons on values already in registers, and loads from lines that are already in L1. These cost on the order of one to a few cycles each, and the processor can often overlap several of them per cycle through superscalar execution.

**Tier 2 — L2 and L3 hits.** These cost tens of cycles. They are not catastrophic, but they are not free, and they limit how much work you can do per operation before latency dominates.

**Tier 3 — DRAM and TLB-missing accesses.** These cost hundreds of cycles. A single dependent DRAM access can dominate the entire cost of a lookup, even if everything else is L1-resident.

Two structural facts follow from this model.

First, **dependent accesses are the enemy.** A pointer chase — load a pointer, then load through it, then load through that — serializes latency. Each hop cannot begin until the previous one completes. A design that resolves a lookup with a single dependent access to a bucket array is fundamentally better positioned than one that requires a chain of dependent loads, unless the chain is short and cache-resident.

Second, **spatial locality amplifies throughput.** If a single cache line contains many useful slots, one miss brings in many candidates. The processor can then examine all of them with Tier-1 work. This is the reason dense open addressing tends to beat pointer-based chaining for small keys: the bucket array is a contiguous array, and a single line covers several slots.

A third fact is subtler: **branch misprediction is a Tier-1 cost that behaves like a Tier-3 cost when it is on the critical path.** A loop that scans slots one at a time and branches on each slot's state is prone to misprediction, because the state of the next slot is data-dependent and effectively random. SIMD group probing sidesteps this by comparing a whole vector of control bytes at once and producing a bitmask, which the code can then process with a small, predictable loop over set bits. The branch structure becomes regular even though the underlying data is not.

With this model in hand, we can state the design goal of a SIMD-accelerated hash table precisely: **minimize the number of cache lines touched per operation, make the touched lines dense with useful metadata, and replace data-dependent branching with vectorized comparisons that produce bitmasks.**

## Open Addressing in Brief

Open addressing stores all entries directly in a single array, called the bucket array or slot array. A key's hash determines a starting index, and collisions are resolved by probing a deterministic sequence of subsequent indices until an empty slot is found (for insertion) or the key is found (for lookup).

The three classical probe sequences are:

- **Linear probing:** probe `h, h+1, h+2, ...` modulo the table size. Simple, cache-friendly, but vulnerable to primary clustering: long runs of occupied slots form, and any key hashing into a run must traverse part of it.

- **Quadratic probing:** probe `h + c1*i + c2*i^2`. Reduces primary clustering but not secondary clustering (keys with the same initial hash follow the same sequence).

- **Double hashing:** probe `h + i*g(key)` for a second hash `g`. Approaches the ideal uniform probe distribution, but each probe is effectively a random access, destroying spatial locality.

For small keys in a cache-resident table, linear probing is usually the fastest of the three despite its clustering, because the probe sequence is contiguous in memory. A run of occupied slots spans a small number of cache lines, and the whole run can be scanned with vectorized comparisons. This is not an accident: the SIMD designs we discuss are essentially linear probing with a much better constant factor.

The load factor — the ratio of stored entries to slots — governs the expected probe count. For linear probing with uniform hashing, the expected number of probes for an unsuccessful search is approximately `(1/2)(1 + 1/(1-α)^2)`, where α is the load factor. At α = 0.5 this is about 2.5 probes; at α = 0.75 it is about 8.5; at α = 0.9 it is about 50.5. The quadratic blow-up near high load factors is why tables keep the load factor bounded and resize when it is exceeded.

A crucial detail is that these formulas assume uniform hashing. Real hash functions are not uniform, and adversarial inputs can degrade them. We return to this later, because SIMD hash tables are more sensitive to hash quality than chaining in some ways and less in others.

## Linear Probing and the Structure of Clusters

To understand why group probing works, it helps to think carefully about what a linear-probing table looks like at a moderate load factor.

Consider a table with 2^k slots and a load factor of 0.5. Half the slots are empty, but they are not evenly distributed. Linear probing produces runs of occupied slots separated by runs of empty slots. The average run length depends on the load factor; at α = 0.5, the expected run length is modest, but the distribution has a long tail. Some runs are long.

When you look up a key, you compute its initial index and scan forward until you find either the key or an empty slot. The scan touches a contiguous region of the array. If the region is short, it fits in one or two cache lines. If it is long, it spans several.

The key insight for SIMD designs is that **the scan is a search over a contiguous byte sequence**, and contiguous byte sequences are exactly what SIMD is good at. If each slot carries a one-byte tag derived from the hash, then scanning for a match is a vectorized byte-compare operation: load sixteen tags, compare against the target tag, get a bitmask of matches, iterate over set bits. The expensive key comparisons only happen for slots whose tag matched, which is rare.

This reframes the problem. Instead of asking "how many probes does this key require?", we ask "how many cache lines does the probe sequence touch, and how many vector operations does it take to scan them?" At α = 0.5, most lookups touch one or two lines. That is the regime where SIMD hash tables shine.

### Clustering and Deletion

Linear probing has a well-known problem with deletion. If you simply empty a slot when deleting an entry, you break the probe sequences of keys that were inserted after the deleted key and probed past it. A subsequent lookup for such a key would stop at the now-empty slot and incorrectly report absence.

The classical fix is the **tombstone**: mark the slot as deleted but not empty, so that lookups continue past it but insertions can reuse it. Tombstones degrade performance because they lengthen probe sequences and inflate the effective load factor. A table that has seen many insert-delete cycles can accumulate tombstones and slow down even at a low live-entry count.

SIMD hash tables handle this with a variant of the tombstone idea, encoded in the control byte. We will see exactly how in a later section; for now, note that the control byte is a natural place to store the "deleted" state, and that the design must reconcile three states — empty, deleted, and occupied — within a single byte's worth of information.

## The Group-Probing Idea

Here is the core idea in one sentence: **partition the bucket array into groups of W slots, where W is the SIMD width in bytes, and probe one group at a time by comparing all W control bytes simultaneously.**

On x86-64 with SSE2, W = 16. With AVX2, W = 32. On AArch64 with NEON, W = 16. The design typically fixes W at compile time based on the target's SIMD width, though portable fallbacks use scalar code that emulates the same semantics.

Each slot has two parts: a control byte and a payload. The control byte encodes the state of the slot and, for occupied slots, a 7-bit tag derived from the hash. The payload is the actual key-value pair (or key, for a set).

A lookup proceeds as follows:

1. Compute the hash of the key. Split it into a tag (the low 7 bits, say) and an index (the remaining bits, reduced modulo the table size).
2. Align the index to a group boundary: `group_index = index & ~(W - 1)`, and `offset = index & (W - 1)`.
3. Load the W control bytes of the group into a SIMD register.
4. Broadcast the tag across a SIMD register.
5. Compare the two registers bytewise, producing a mask of matching bytes.
6. Convert the mask to an integer bitmask.
7. Clear the bits below `offset` (for the first group only), since those slots precede the probe start.
8. While the bitmask is nonzero, extract the lowest set bit, compute the corresponding slot index, and compare the full key. If it matches, return the value.
9. If the bitmask is exhausted and the group contains no empty slot, advance to the next group and repeat. If the group contains an empty slot, the key is absent.

The elegance is that steps 3 through 7 are a constant number of instructions regardless of how many slots match. The variable work — full key comparisons — happens only for slots whose tag matched, which is roughly 1/128 of occupied slots for a 7-bit tag. The loop over set bits is short and predictable.

### Why This Beats Scalar Scanning

A scalar linear-probing table would scan slots one at a time: load control byte, compare to tag, branch, load key, compare, branch. Each iteration has a data-dependent branch that is hard to predict. The SIMD version replaces the per-slot branching with a single vector compare and a tight loop over set bits, which the branch predictor handles well because the number of iterations is small and the loop is regular.

There is a second benefit: the comparison is done on control bytes only, not on keys. Keys can be large (strings, structs), and comparing them is expensive. By filtering on a small tag first, the design avoids almost all key comparisons for unsuccessful lookups and most key comparisons for successful ones.

### The Group Size Trade-off

Choosing W is a trade-off. Larger W means fewer groups to scan for a given probe length, but it also means more wasted work when the probe starts in the middle of a group. With W = 16 and a random offset, on average half the group's slots are before the probe start and are masked out. With W = 32, three-quarters are masked out. The wasted work is cheap (it is Tier-1 work), but it is not free.

There is also a memory-density consideration. The control bytes are stored in a separate array from the payloads in some designs, or interleaved in others. Separate control-byte arrays give denser metadata (more control bytes per cache line) but require an extra dependent load to reach the payload. Interleaved layouts put the control byte next to the payload, so a single line covers fewer slots but the payload is already in cache when the tag matches.

Abseil's `flat_hash_map` uses a separate control-byte array. F14 uses a chunked layout that interleaves tags and payloads within fixed-size chunks. Both are reasonable; the choice depends on key size and access pattern. For large payloads, separate control bytes win because the metadata scan stays dense. For small payloads, interleaving can win because the payload load is free once the tag matches.

## Control Bytes: The Metadata That Makes It Work

The control byte is the heart of the design. It must encode three things:

1. Whether the slot is empty.
2. Whether the slot is deleted (tombstone).
3. For occupied slots, a tag derived from the hash.

A common encoding reserves two special values: `0x80` for empty and `0xFE` for deleted, with the remaining 126 values (0x00 through 0x7D) used as tags. The high bit of an occupied slot's control byte is therefore always 0, which is convenient: a signed byte comparison can distinguish occupied slots from empty/deleted ones.

Why 7 bits of tag rather than 8? Because the special values consume two of the 256 possible byte values. With 7 bits you get 128 tags, minus two special values, leaving 126 usable tags. The false-positive rate for a tag match is about 1/128, which is small enough that full key comparisons are rare.

### Why a Tag at All?

The tag is not strictly necessary for correctness — you could compare full keys directly. But it is essential for performance, because it lets you reject non-matching slots without touching their payloads. For string keys, this is the difference between comparing a few bytes and comparing an entire string. For large structs, it avoids loading the struct entirely.

The tag also makes the SIMD comparison meaningful. Comparing full keys with SIMD is possible for fixed-size keys (e.g., 4-byte or 8-byte integers), but for variable-size keys it is not. The control byte reduces every slot to a single byte that can be compared uniformly.

### The Empty and Deleted Sentinels

The choice of `0x80` for empty and `0xFE` for deleted is not arbitrary. `0x80` has its high bit set and no low bits, so it is easy to detect with a mask. `0xFE` has all bits except the low bit set, so it is distinct from any tag. Both are chosen so that a single SIMD compare against the empty sentinel can detect whether a group contains any empty slot — which is how the lookup loop knows when to stop.

This is a subtle but important point: the lookup loop terminates when it encounters a group containing an empty slot, because linear probing guarantees that if the key were present, it would have been found before the first empty slot. Detecting "group contains an empty slot" is a single vector compare against the empty sentinel followed by a bitmask test. This is much cheaper than scanning each slot individually.

### Deleted Slots and the Tombstone Problem

Deleted slots (`0xFE`) are skipped during lookup but can be reused during insertion. The lookup loop must treat them as "continue probing" rather than "stop," so the termination condition is specifically "group contains an empty slot," not "group contains a non-occupied slot."

This means the vector compare against the empty sentinel is the critical one. A group full of deleted slots does not terminate the probe; a group with at least one empty slot does. The implementation must therefore distinguish empty from deleted in the termination check, which it does by comparing against `0x80` specifically.

Tombstones still degrade performance, because they occupy slots that could otherwise hold live entries. A table that has churned heavily can have a high tombstone density and thus longer probe sequences. Most implementations mitigate this by rehashing (or "cleaning") when the tombstone count exceeds a threshold, effectively rebuilding the table without tombstones. The threshold is a tuning parameter; too low and you rehash too often, too high and probe sequences lengthen.

## Group Operations in Detail

Let us make the group operations concrete. The essential primitives are:

- **Match a tag:** compare a vector of control bytes against a broadcast tag, producing a bitmask.
- **Match empty:** compare a vector of control bytes against the empty sentinel, producing a bitmask.
- **Match empty or deleted:** compare against both sentinels and OR the masks, used during insertion to find a reusable slot.

The bitmask is a W-bit integer (16 bits for SSE2, 32 for AVX2). Iterating over set bits uses the classic `x & (x - 1)` trick to clear the lowest set bit, and `ctz` (count trailing zeros) to find its position. Both are single instructions on modern hardware.

Here is pseudocode for a lookup:

```
function lookup(key):
    h = hash(key)
    tag = h & 0x7F
    index = (h >> 7) & mask   # mask = table_size - 1
    group_start = index & ~(W - 1)
    offset = index & (W - 1)

    control = control_bytes[group_start .. group_start + W)
    matches = simd_match(control, tag)
    matches &= ~((1 << offset) - 1)   # only for the first group

    while true:
        while matches != 0:
            bit = ctz(matches)
            slot = group_start + bit
            if payload[slot].key == key:
                return payload[slot].value
            matches &= matches - 1

        empties = simd_match(control, EMPTY)
        if empties != 0:
            return NOT_FOUND

        group_start = (group_start + W) & mask
        control = control_bytes[group_start .. group_start + W)
        matches = simd_match(control, tag)
```

There are several details worth noting.

**Wraparound.** When `group_start + W` exceeds the table size, it wraps to zero. This is why the table size is a power of two: the mask is a bitwise AND, and wraparound is free. It also means a probe sequence can wrap around the end of the array, which is fine for correctness but means a group can straddle the boundary — hence the modular arithmetic in the loop.

**The offset mask.** Only the first group needs the offset mask; subsequent groups start at offset zero. Getting this wrong is a common bug, because it causes the lookup to miss keys that hash to slots before the probe start.

**Empty check ordering.** The empty check must happen after the match check, because a group could contain both a matching tag and an empty slot. If you checked empty first, you would incorrectly terminate.

### Insertion

Insertion is similar, but with a twist: it must find a slot that is either empty or deleted. The probe sequence is the same, but the termination condition is "group contains an empty or deleted slot," and the insertion point is the first such slot found.

```
function insert(key, value):
    h = hash(key)
    tag = h & 0x7F
    index = (h >> 7) & mask
    group_start = index & ~(W - 1)
    offset = index & (W - 1)

    control = control_bytes[group_start .. group_start + W)
    available = simd_match(control, EMPTY) | simd_match(control, DELETED)
    available &= ~((1 << offset) - 1)

    while true:
        if available != 0:
            bit = ctz(available)
            slot = group_start + bit
            control_bytes[slot] = tag
            payload[slot] = (key, value)
            size += 1
            if control_bytes[slot] was EMPTY:
                empty_count -= 1
            return

        group_start = (group_start + W) & mask
        control = control_bytes[group_start .. group_start + W)
        available = simd_match(control, EMPTY) | simd_match(control, DELETED)
```

Note that the insertion prefers the first available slot in probe order, which is the standard linear-probing behavior. This keeps probe sequences short and preserves the invariant that a key is always found before the first empty slot.

### Deletion

Deletion is the simplest of the three: find the slot, set its control byte to `DELETED`, and optionally destroy the payload. The slot is not emptied, because emptying it would break probe sequences.

```
function erase(key):
    slot = find_slot(key)
    if slot == NOT_FOUND:
        return
    control_bytes[slot] = DELETED
    destroy(payload[slot])
    size -= 1
    deleted_count += 1
    if deleted_count > threshold:
        rehash()
```

The `deleted_count` tracking is what triggers tombstone cleanup. A common policy is to rehash when `deleted_count` exceeds some fraction of the table size, or when the number of tombstones exceeds the number of live entries.

## Growth, Rehashing, and Capacity

The table must grow when the load factor exceeds a threshold. For linear probing, the threshold is typically 0.5 to 0.875, with lower thresholds reducing probe lengths at the cost of more memory.

Growth doubles the table size, which preserves the power-of-two invariant. Every entry must be reinserted into the new table, because the index computation depends on the table size (the mask changes). Rehashing is O(n) and amortized over the insertions that triggered it.

There is a subtlety specific to SIMD tables: because the index is derived from the high bits of the hash (after the tag is split off), doubling the table size uses one more bit of the hash. This is fine as long as the hash has enough bits and good avalanche properties. If the hash is weak in the high bits, growth can produce clustering.

### The Tag and the Index

The split between tag and index matters. If the tag is the low 7 bits and the index is the next bits, then two keys that differ only in the low 7 bits have the same index but different tags. This is exactly what you want: they collide in the same group but are distinguished by tag. Conversely, two keys that differ only in the high bits have different indices but possibly the same tag; they land in different groups, so the tag collision is harmless.

The choice of which bits go to the tag versus the index interacts with the hash function. A good hash function distributes all bits uniformly, so any split works. A weak hash function might have poor entropy in the low bits, in which case using them as a tag is wasteful. Most implementations use a high-quality hash (e.g., a variant of MurmurHash, xxHash, or a multiply-shift scheme) precisely to avoid this issue.

### Rehashing and Tombstones

Rehashing also cleans up tombstones, because the new table has no deleted slots. This is a second reason to rehash: even if the live-entry count is low, a high tombstone count warrants a rebuild.

The interaction between growth and tombstone cleanup can be subtle. If you grow only when the live-entry load factor is high, you might never clean up tombstones in a workload that inserts and deletes repeatedly at a stable size. A separate tombstone-triggered rehash handles this case.

## SIMD Portability and Fallbacks

The design assumes SIMD, but not every target has it, and not every compiler exposes it portably. There are three approaches.

**Intrinsics with target-specific code paths.** Use `<immintrin.h>` on x86 and `<arm_neon.h>` on AArch64, with preprocessor guards. This gives the best performance but requires maintaining multiple code paths.

**Compiler auto-vectorization.** Write the control-byte scan as a loop over a fixed-size array and hope the compiler vectorizes it. This is unreliable; compilers often fail to vectorize due to aliasing or alignment concerns.

**Scalar fallback.** Emulate the group operations with a scalar loop. This is slower but correct, and it is the right choice for targets without SIMD or for portability testing.

A common pattern is to define the group operations as a small set of functions (`match_byte`, `match_empty`, `match_empty_or_deleted`) and provide both SIMD and scalar implementations, selected at compile time. The rest of the table logic is written against these functions and is agnostic to the implementation.

### Bitmask Width

The bitmask width equals the SIMD width in bytes. On SSE2 it is 16 bits; on AVX2 it is 32 bits; on AVX-512 it is 64 bits. The table logic must handle all three, which is why the group size is usually a compile-time constant rather than a runtime value.

There is a subtle interaction with the offset mask: `(1 << offset) - 1` must be computed in the bitmask's width. For a 64-bit mask and offset 63, this is fine; for offset 64 it would overflow, but offset is always less than the group size, so the maximum is 63 for AVX-512. This is a place where off-by-one errors are easy to make.

## Hash Quality and Adversarial Inputs

Hash tables are vulnerable to algorithmic complexity attacks: an adversary who knows the hash function can craft keys that all collide, degrading operations to O(n). This is true for chaining and for open addressing alike, but the consequences differ.

For SIMD tables, a collision attack means all keys land in the same group (or nearby groups), and the tag filter does nothing because all tags match. Lookups degrade to full key comparisons over a long probe sequence. The table is still correct, but its performance collapses.

The standard defense is a randomized hash function with a secret seed, so the adversary cannot predict collisions. Many implementations use a per-process random seed mixed into the hash. This is not a cryptographic guarantee, but it raises the bar substantially.

There is a second consideration: the tag reduces the effective collision rate, but only if the hash is uniform. A weak hash with poor low-bit entropy will produce many tag collisions even without an adversary. This is why SIMD tables often use a stronger hash than chained tables: the tag's value depends on the hash's distribution.

### The Cost of Hashing

Hashing is not free. For short integer keys, the hash is a few arithmetic operations. For strings, it is a pass over the bytes. In a table with high hit rates, the hash cost can be a significant fraction of the total.

SIMD tables do not change this, but they do change the relative cost. Because the table operations themselves are so cheap, the hash becomes a larger fraction of the total. This is an argument for fast, high-quality hashes (xxHash, wyhash, or hardware CRC where available) over slower but stronger ones.

## Iteration, Pointer Stability, and API Consequences

One of the most important practical differences between chained and open-addressing hash tables is the stability of element addresses. In a chained table, each element is a separately allocated node; its address is stable until erased. In an open-addressing table, elements live in the bucket array, which is reallocated on growth; addresses are stable only until the next rehash.

This has profound API consequences. If your code stores pointers or references into the table, an open-addressing table will invalidate them on growth. This is why `std::unordered_map` (chained) guarantees reference stability, while `absl::flat_hash_map` does not. If you need stable references, you must either store them indirectly (e.g., store `unique_ptr` values) or use a node-based container.

Iteration order is another consequence. In a chained table, iteration order is roughly insertion order (modulo bucket order). In an open-addressing table, iteration order is bucket order, which is effectively random with respect to insertion. If your code depends on iteration order — for reproducibility, for example — an open-addressing table will surprise you.

These are not bugs; they are design trade-offs. The performance benefit of open addressing comes precisely from abandoning the indirection that gives stable addresses. If you need stable addresses, you pay for them.

### Iteration Performance

Iterating an open-addressing table is fast, because the bucket array is contiguous. You can skip empty slots with the same SIMD control-byte scan used for lookup: compare against empty, invert the mask, and iterate over occupied slots. This makes iteration roughly proportional to table size, not entry count, which is a disadvantage for sparse tables but an advantage for dense ones.

Chained tables iterate over buckets and then over chains, which involves pointer chasing and is less cache-friendly. For large tables, open addressing usually wins on iteration despite the sparse-slot overhead.

## Comparison with Chaining and Other Designs

It is worth situating SIMD open addressing against the alternatives.

**Separate chaining.** Each bucket holds a pointer to a linked list of entries. Lookups follow the chain, comparing keys. Advantages: stable addresses, predictable behavior under high load factor (chains grow but the bucket array does not), and simple deletion. Disadvantages: pointer chasing, poor cache locality, and per-node allocation overhead. For small keys in cache-resident tables, chaining is usually slower than open addressing.

**Robin Hood hashing.** An open-addressing variant that equalizes probe lengths by displacing entries with shorter probe distances. This bounds the maximum probe length, which is useful for real-time systems and for reducing tail latency. It is compatible with SIMD group probing, though the displacement logic complicates insertion. Some implementations combine the two.

**Cuckoo hashing.** Uses two (or more) hash functions and two tables, with each key stored in one of its two candidate slots. Lookups are O(1) worst case (two probes), but insertions can trigger eviction chains and require rehashing. Cuckoo hashing has excellent worst-case lookup but poor spatial locality for large tables.

**Hopscotch hashing.** A variant that keeps each key within a small neighborhood of its home bucket, using a bitmap to track occupancy. It bounds probe lengths and has good locality, but the neighborhood management is complex.

SIMD open addressing is not always the best choice. It is best when keys are small to medium, the table is cache-resident or nearly so, and lookups dominate. It is less compelling when keys are large (the tag filter helps, but payload loads dominate), when the table is much larger than cache (every probe is a miss regardless of design), or when stable addresses are required.

### The Load Factor Trade-off

SIMD tables typically run at higher load factors than chained tables, because the vectorized probe makes longer probe sequences cheap. A chained table might run at load factor 1.0 (one entry per bucket on average), while a SIMD table might run at 0.875. The higher load factor saves memory, which matters for large tables.

But higher load factors also mean longer probe sequences and more cache lines touched. The optimal load factor depends on the workload: read-heavy workloads can afford higher load factors, while write-heavy workloads benefit from lower ones because insertions are more expensive at high load.

## Concurrent Variants

Making a SIMD hash table concurrent is harder than making a chained table concurrent, because the bucket array is a single contiguous structure and resizing affects all of it.

Several approaches exist.

**Striped locking.** Partition the table into stripes, each protected by a lock. This is simple but suffers from contention on hot keys and from the difficulty of resizing while other stripes are active.

**Read-copy-update (RCU).** Readers access the table without locks, while writers create a new version and swap it in. This gives excellent read performance but requires careful memory reclamation and is only suitable when reads dominate.

**Lock-free with atomic control bytes.** The control byte can be made atomic, allowing lock-free insertion and lookup. Deletion is harder because of the tombstone problem. This is an active area of research, and implementations exist but are less mature than their single-threaded counterparts.

**Sharding.** Split the table into independent shards, each a separate SIMD table. This is the most practical approach: it reduces contention, allows independent resizing, and is easy to reason about. The downside is that operations spanning multiple shards (e.g., iteration over all entries) must coordinate.

For most applications, sharding is the right answer. A sharded SIMD hash table with, say, 64 shards gives good concurrency with modest complexity.

## When Not to Use a SIMD Hash Table

The design has real costs, and it is worth being explicit about when they dominate.

**When you need stable references.** As discussed, open addressing invalidates references on growth. If your API promises stability, you need a node-based container or an indirection layer.

**When keys are large and comparisons are expensive.** The tag filter reduces comparisons, but if the key comparison is very expensive (e.g., long strings with common prefixes), the cost is dominated by comparisons, not by probing. A design that reduces comparisons further (e.g., storing a full hash alongside the key) might help.

**When the table is much larger than cache.** If every probe is a DRAM access, the SIMD advantage shrinks, because the bottleneck is latency, not the number of slots examined. Chaining can be competitive here because it touches fewer cache lines per operation in some cases (one bucket, then the chain head).

**When iteration order matters.** If your code depends on deterministic iteration order, open addressing will not provide it.

**When the hash function is weak.** SIMD tables amplify the consequences of a weak hash, because the tag depends on the hash's distribution. A weak hash can cause tag collisions and clustering.

**When deletion is frequent and rehashing is expensive.** Tombstones degrade performance, and rehashing is O(n). A workload with heavy insert-delete churn may spend significant time rehashing.

## Conclusion of the Opening Sections

The SIMD-accelerated open-addressing hash table is a case study in designing for the memory hierarchy. Its central idea — a one-byte control value per slot, compared sixteen or thirty-two at a time — is simple, but it reshapes the entire design: how deletion works, how growth works, what API guarantees are possible, and how the table behaves under adversarial input.

The design is not universally superior. It trades pointer stability, iteration order determinism, and worst-case deletion behavior for cache efficiency and raw lookup speed. Whether that trade is worth it depends on the workload, and the right answer is often to use a well-tested library rather than to write your own.

In the sections that follow, we will go deeper into the implementation details: the exact bit manipulation for group operations, the memory layout choices and their cache implications, the interaction between hashing and tag selection, the engineering of rehashing at scale, and the practical question of how to measure whether a SIMD hash table is actually helping your workload. We will also examine the concurrent design space in more detail and look at how the same ideas apply to other data structures.

## Bit Manipulation and the Microarchitecture of Group Probing

The previous sections described group probing at the level of pseudocode. This section descends to the actual instructions and the microarchitectural details that determine whether the design delivers on its promise. The gap between pseudocode and fast code is often a factor of two, and it lives in the bit manipulation.

Start with the SIMD compare. On x86-64 with SSE2, the control bytes for a group of 16 slots are loaded with `_mm_loadu_si128` (unaligned load) or `_mm_load_si128` if the control array is 16-byte aligned. The tag is broadcast with `_mm_set1_epi8`. The comparison is `_mm_cmpeq_epi8`, which produces a vector of 0x00 or 0xFF bytes. Converting that to a 16-bit mask is `_mm_movemask_epi8`, which extracts the high bit of each byte. This is the canonical sequence, and it is three instructions plus the load.

The latency of `_mm_movemask_epi8` is not zero. On many Intel microarchitectures it has a latency of 2–3 cycles and a throughput of 1 per cycle. On AMD Zen it is similar. This matters because the mask feeds the bit-iteration loop, which is on the critical path. For a lookup that finds a match in the first group, the chain is: load control, compare, movemask, ctz, load payload, compare key. The movemask latency is a small but real fraction of the total.

With AVX2, the group is 32 slots. The compare is `_mm256_cmpeq_epi8` and the mask is `_mm256_movemask_epi8`, which returns a 32-bit integer. The same structure applies, but the mask is wider, and the offset mask must be computed in 32-bit arithmetic. The wider group means fewer iterations for long probe sequences, but the wasted work at the start of the probe is larger: with a random offset, three-quarters of the group is masked out on average.

AVX-512 changes the picture. The compare is `_mm512_cmpeq_epi8_mask`, which returns a 64-bit mask register directly. There is no separate movemask instruction, and the mask can be used in masked operations. This reduces the instruction count and the latency. However, AVX-512 is not universally available, and on some processors it causes frequency throttling for wide vector operations. The design must therefore be able to fall back to AVX2 or SSE2 without changing the table logic.

The bit-iteration loop is where the mask is consumed. The classic idiom is:

```c
while (mask) {
    int bit = __builtin_ctzll(mask);
    // process slot at group_start + bit
    mask &= mask - 1;
}
```

`__builtin_ctzll` compiles to `tzcnt` or `bsf` depending on the target. `mask &= mask - 1` clears the lowest set bit. Both are single-cycle instructions on modern hardware. The loop is short—typically zero to two iterations for a successful lookup—and the branch predictor handles it well because the loop trip count is small and the pattern is not deeply data-dependent.

The offset mask is the first place where bugs hide. For the first group, slots before the probe start must be ignored. The mask is `(1 << offset) - 1`, and it must be computed in the same width as the bitmask. In C, `1 << offset` is undefined for offset ≥ 31 if `1` is an `int`. The fix is to use `1ULL << offset` and cast appropriately, or to use a lookup table for small offsets. For a 64-bit mask, `1ULL << offset` is safe for offset < 64. Since offset is always less than the group size (16, 32, or 64), this is fine as long as the group size is at most 64. If a future SIMD width exceeds 64 bytes, the mask width would exceed 64 bits, and the design would need a different representation.

The empty check uses the same compare machinery. To detect whether a group contains an empty slot, compare the control bytes against `0x80` and check whether the resulting mask is nonzero. This is one extra compare and one extra movemask per group. In a lookup that finds the key in the first group, the empty check is often unnecessary because the match is found first. But the code must still perform it to decide whether to continue probing. A common optimization is to combine the match mask and the empty mask: if the match mask is nonzero, process matches; if the empty mask is nonzero, stop; otherwise continue. The order matters for correctness, as discussed earlier.

There is a subtle interaction with the "deleted" sentinel. The empty check must specifically test for `0x80`, not for "not a tag." A group full of deleted slots has no empty slot, so probing must continue. This means the implementation cannot simply test "is there any byte with the high bit set?" because deleted (`0xFE`) also has the high bit set. It must compare against `0x80` exactly. Some implementations use `0x80` for empty and `0xFE` for deleted, and rely on the fact that `0xFE` is not equal to `0x80`. The compare is exact, so this works.

Prefetching is the next microarchitectural lever. When a probe sequence spans multiple groups, the next group's control bytes can be prefetched while the current group is being processed. The hardware prefetcher often does this automatically for linear access patterns, but software prefetch (`_mm_prefetch`) can help when the access is not perfectly linear due to wraparound. The payload for a matched slot can also be prefetched once the tag match is known, overlapping the payload load with the remaining bit-iteration.

Finally, the group size must be chosen with the target's cache line in mind. A 64-byte cache line holds four 16-byte groups, two 32-byte groups, or one 64-byte group. If the group size is 16, a single cache line can serve up to four group probes, which is beneficial for long probe sequences. If the group size is 32, a line serves two groups. If 64, one group. The trade-off is between the number of groups per line and the wasted work per group. For most workloads, 16 or 32 is the sweet spot.

## Memory Layout and Cache Behavior

The control bytes can be stored in a separate array or interleaved with the payloads. This choice has first-order effects on cache behavior, and it is worth analyzing in detail.

In the split layout, the table consists of two arrays: a control array of `capacity` bytes, and a payload array of `capacity` slots. The control array is dense: 64 control bytes per cache line. A group probe loads 16 or 32 control bytes, which fits within one cache line if the control array is aligned to the group size. The payload array is accessed only when a tag matches. For a successful lookup, the payload access is a separate cache line (unless the payload happens to be in cache). For an unsuccessful lookup, no payload access occurs.

The split layout's advantage is that the control scan is extremely cache-efficient. A long probe sequence touches only control lines, which are dense with metadata. The payload lines are touched only for actual matches, which are rare. This is ideal when payloads are large, because the metadata scan does not bring in large payload lines.

The disadvantage is the extra dependent load: the control load must complete before the payload load can begin. This adds one level of latency to the critical path. However, the control load is usually an L1 hit (the control array is small relative to the payload array), so the added latency is small compared to the payload load if the payload is in a lower cache level.

In the interleaved layout, each slot contains its control byte followed by its payload. A group of 16 slots spans 16 × (1 + payload_size) bytes. If the payload is 8 bytes, a slot is 9 bytes, and 16 slots span 144 bytes, or about 2.25 cache lines. The control bytes are not contiguous; they are interleaved with payloads. To compare 16 control bytes, the SIMD load must gather them from non-contiguous locations, which is not possible with a single load. This is why interleaved layouts often use a different structure: they store the control bytes for a group in a separate small array within a chunk, or they use a chunked layout where each chunk has its own control bytes and payloads.

F14's chunked layout is an example. A chunk is a fixed-size block (e.g., 64 bytes) that contains a small control array and a set of slots. The control array is contiguous within the chunk, so SIMD compare works. The payloads are interleaved with the control array within the chunk. This gives the benefit of a single cache line (or a few lines) containing both metadata and payloads, at the cost of lower metadata density. The chunk size is chosen so that a chunk fits in one or two cache lines.

The choice between split and chunked depends on the payload size. For payloads of 8 bytes or less, chunked can be better because the payload is already in cache when the tag matches. For payloads larger than 16 bytes, split is usually better because the metadata scan remains dense and the payload is loaded only when needed.

Alignment is critical in both layouts. The control array should be aligned to the SIMD width (16 or 32 bytes) so that group loads do not split cache lines. If the control array is not aligned, a 16-byte load can straddle two cache lines, doubling the number of cache lines touched per group probe. Most implementations allocate the control array with `posix_memalign` or `aligned_alloc` to ensure alignment.

Huge pages are another lever. A large table (say, 100 MB) spans many 4 KB pages, and the TLB may not have enough entries to cover it. A TLB miss adds latency comparable to a cache miss. Using 2 MB huge pages reduces TLB pressure by a factor of 512. On Linux, `madvise(MADV_HUGEPAGE)` or `mmap` with `MAP_HUGETLB` can be used. The benefit is workload-dependent: if the table fits in L2 or L3, TLB is not a bottleneck; if it is much larger than L3, huge pages can help significantly.

The probe sequence's memory access pattern is also relevant. Linear probing accesses consecutive groups, which is a linear access pattern. The hardware prefetcher detects this and prefetches upcoming lines. Wraparound breaks the pattern, but wraparound is rare for short probe sequences. For long probe sequences, the access is still linear until the wrap, so prefetching works most of the time. This is a hidden advantage of linear probing over double hashing, which has a random access pattern that defeats prefetchers.

Finally, the "empty" initialization cost matters. The control array must be initialized to `0x80` (empty) before use. For a table of 1 billion slots, that is 1 GB of memory to write, which is a significant cost. Some implementations use `calloc` and choose `0x00` as empty to get zeroed pages from the OS for free, but then `0x00` cannot be a tag. The tag space shrinks, or the tag encoding changes. This is a real trade-off between initialization cost and tag space. For large tables, the initialization cost can dominate the first insertion, so lazy initialization or `calloc` tricks are worth considering.

## Hash Function and Tag Selection Engineering

The hash function is not a black box. Its properties determine the tag distribution, the index distribution, and the probe lengths. A SIMD hash table is more sensitive to hash quality than a chained table, because the tag filter depends on the hash's low bits (or whichever bits are used for the tag) being uniformly distributed.

The standard split is: use the low 7 bits as the tag, and the next `k` bits as the index, where `2^k` is the table size. This requires the hash to have good entropy in the low `7 + k` bits. For a table with 1 million slots, `k = 20`, so the low 27 bits must be well-distributed. Most modern hash functions (xxHash, wyhash, MurmurHash3) satisfy this. A simple multiplicative hash may not: the low bits of a multiply are poorly mixed, so you would take the high bits for the index and the next bits for the tag.

Consider the multiply-shift hash: `h = (key * C) >> (64 - k)`, where `C` is a large odd constant (e.g., the golden ratio). This uses the high `k` bits of the product. The low bits of the product are essentially the low bits of the key times `C`, which may have patterns. If you need a tag, you can take the next 7 bits below the index bits: `tag = (key * C) >> (64 - k - 7) & 0x7F`. This uses bits that are better mixed than the low bits. The choice of which bits to use is a design decision that should be validated with a distribution test.

For string keys, the hash function is more expensive. A common approach is to process the string in 8-byte chunks using a multiply-xor loop, or to use hardware CRC32 instructions (`_mm_crc32_u64`) which are fast and have good avalanche properties. CRC32 is not cryptographic, but for hash table use it is sufficient if combined with a random seed to prevent adversarial collisions. The seed can be mixed into the initial value or the final value.

The tag size is a trade-off. A 7-bit tag gives a false-positive rate of about 1/128. For a successful lookup, the expected number of full key comparisons is 1 plus the expected number of tag collisions before the match. At a load factor of 0.5, the expected number of occupied slots scanned before the match is small, so the number of tag collisions is small. For an unsuccessful lookup, the expected number of tag collisions is the number of occupied slots in the probe sequence divided by 128. For a probe sequence of length 10, that is about 0.08, so most unsuccessful lookups perform zero key comparisons. This is the power of the tag filter.

If the tag is too small, tag collisions increase and key comparisons dominate. If the tag is too large, the control byte cannot hold it (unless you use a separate tag array). Some designs use a 16-bit tag stored in a separate array, reducing the false-positive rate to 1/65536. This costs more memory (2 bytes per slot instead of 1) and requires a 16-bit SIMD compare, which is less efficient than 8-bit compares. The benefit is fewer key comparisons, which matters for expensive keys. For most workloads, 7 bits is the right balance.

The hash function must also be resistant to adversarial inputs. If an attacker can choose keys that collide in the tag bits, the tag filter becomes useless. A randomized seed prevents this: the attacker does not know the seed, so they cannot predict the tag. The seed should be per-process or per-table-instance, and it should be mixed into the hash in a way that affects all bits. A common pattern is to use a keyed hash (e.g., SipHash) for security-sensitive applications, but SipHash is slower than xxHash. For non-adversarial workloads, a fast hash with a random seed is sufficient.

Finally, the cost of hashing should be measured. For integer keys, the hash is a few cycles. For strings, it can be tens of cycles per key. In a table with a high hit rate, the hash is a significant fraction of the total lookup cost. SIMD-accelerated string hashing (e.g., using AVX2 to process 32 bytes at a time) can reduce this cost. The trade-off is complexity and portability.

## Rehashing at Scale and Memory Management

Rehashing is the most expensive operation in an open-addressing hash table. It requires allocating a new array, reinserting every entry, and freeing the old array. For a table with millions of entries, this is a multi-millisecond pause, which is unacceptable for latency-sensitive applications.

The standard approach is amortized growth: double the table size when the load factor exceeds a threshold, and spread the cost over the insertions that triggered the growth. But the rehash itself is still a stop-the-world operation. For a single-threaded table, this is usually acceptable if the table is not too large. For a concurrent table, it is a major challenge.

Several techniques can reduce rehashing cost. First, choose a growth factor that balances memory waste and rehash frequency. Doubling is standard; some implementations use 1.5x to reduce memory waste at the cost of more frequent rehashes. Second, use `reserve` to preallocate when the number of insertions is known in advance, avoiding intermediate rehashes. Third, use a tombstone cleanup rehash that does not grow the table but removes deleted slots. This is cheaper than a full rehash because it only touches occupied slots and can be done in place if the table is not growing.

Parallel rehashing is possible: split the old table into chunks and have multiple threads reinsert entries into the new table. The new table must be preallocated to its full size, and the reinsertion must be thread-safe. This can reduce the wall-clock time of a rehash by the number of threads, at the cost of synchronization. For a table with 100 million entries, a parallel rehash can turn a 100 ms pause into a 10 ms pause on 16 cores.

Memory allocation is another consideration. The bucket array should be allocated with alignment to the SIMD width and, if possible, with huge pages. Using `mmap` directly gives control over alignment and huge pages. Using `malloc` is simpler but may not give the desired alignment or huge pages. For large tables, `mmap` with `MAP_HUGETLB` or `madvise(MADV_HUGEPAGE)` is worth the extra code.

The control array and payload array can be allocated separately or as one block. Separate allocation allows the control array to be aligned independently and to be smaller (1 byte per slot vs. payload size). One block reduces the number of allocations and improves locality between control and payload, but makes alignment harder. Most implementations use separate allocations for the split layout.

The "empty" initialization cost is significant for large tables. Writing 1 GB of `0x80` takes time proportional to memory bandwidth. If the table is allocated with `mmap`, the pages are zero-filled by the OS on first touch, so writing `0x80` is a separate pass. Some implementations use `0x00` as empty and `calloc` to get zeroed pages for free, but then the tag space is reduced. A compromise is to use a lazy initialization scheme where control bytes are initialized in chunks as they are first accessed, but this complicates the probe logic.

Finally, the load factor threshold should be tuned. A higher threshold (e.g., 0.875) uses less memory but causes more rehashes and longer probe sequences. A lower threshold (e.g., 0.5) uses more memory but keeps probe sequences short. For read-heavy workloads, a higher threshold is often fine. For write-heavy workloads, a lower threshold reduces the cost of insertions. The optimal threshold depends on the workload and should be measured.

## Measuring Performance and Avoiding Benchmark Traps

A hash table benchmark that does not control for cache effects, key distribution, and load factor is worse than useless: it is misleading. The performance of a SIMD hash table varies by an order of magnitude depending on whether the table fits in L1, L2, L3, or DRAM. A benchmark that uses a small table and reports "100 million lookups per second" tells you nothing about a large table.

The first rule is to measure at multiple table sizes. A table of 1,000 entries fits in L1 (if the payload is small). A table of 100,000 entries fits in L2. A table of 10 million entries fits in L3. A table of 1 billion entries is DRAM-bound. The design's advantages are most pronounced in the L1/L2 regime, where the SIMD probe keeps everything in cache. In the DRAM regime, the bottleneck is memory latency, and the SIMD advantage shrinks.

The second rule is to measure at multiple load factors. The probe length grows quadratically as the load factor approaches 1. A benchmark at load factor 0.5 is not comparable to one at 0.9. Report the load factor or, better, sweep it.

The third rule is to use realistic key distributions. Random keys from a uniform distribution are the best case for hashing. Real-world keys (e.g., strings with common prefixes, integers with locality) can behave differently. If the hash function is weak, the benchmark will overestimate performance. Use a mix of random and structured keys.

The fourth rule is to measure cache misses and branch misses, not just throughput. `perf stat` can report `cache-misses`, `branch-misses`, and `instructions per cycle`. A SIMD hash table should have fewer branch misses than a scalar one, and the cache miss count should reflect the table size. If the cache miss count is high, the SIMD advantage is being masked by memory latency.

The fifth rule is to distinguish latency from throughput. A single-threaded lookup is latency-bound: the time is dominated by the dependent chain of loads. A multi-threaded workload with many independent lookups is throughput-bound: the processor can overlap misses from different lookups. SIMD helps both, but the relative benefit differs. For latency-bound workloads, the critical path is the control load, the compare, the movemask, the payload load, and the key compare. Reducing any of these helps. For throughput-bound workloads, the total number of cache lines touched and the instruction count matter more.

The sixth rule is to benchmark insertion and deletion separately from lookup. Insertion is more expensive because it must find an available slot and may trigger a rehash. Deletion is cheap but leaves tombstones, which degrade subsequent operations. A benchmark that only measures lookup will miss the tombstone accumulation problem.

The seventh rule is to use a batch API if available. Many SIMD hash tables offer a `find` for multiple keys at once, which can be vectorized across keys. This is a different optimization: instead of vectorizing within a group, you vectorize across lookups. The two can be combined. Batch lookups are useful in query processing and other data-intensive workloads.

Finally, beware of compiler optimizations that eliminate the benchmark. If the results of lookups are not used, the compiler may remove them. Use `volatile` or a checksum to prevent this. Also, beware of benchmark harness overhead: a loop that calls `clock_gettime` per lookup will measure the clock, not the table. Use `rdtsc` or a high-resolution timer around a batch of operations.

The engineering of a SIMD hash table is inseparable from the engineering of its benchmarks. The design choices—group size, tag size, layout, load factor—are all trade-offs that must be evaluated empirically. The cost model in the earlier sections gives you the intuition; the benchmark gives you the answer.
