---
title: "The Anatomy of Parallel Directory Indexing: HTree, Extent Trees, and the Cost of Name Lookup"
description: "A deep dive into how modern file systems index directory entries, the data structures involved (HTree, B-trees, extent trees), and the performance implications for parallel workloads, including cache behavior, lock contention, and scalability."
date: "2026-05-25"
author: "Leonardo Benicio"
tags: ["file systems","directory indexing","HTree","extent trees","parallel I/O","metadata","systems design"]
categories: ["Systems","File Systems","Parallel Computing"]
draft: false
cover: "https://cdn.lbenicio.dev/static/images/blog/the-anatomy-of-parallel-directory-indexing-htree-extent-trees-and-the-cost-of-name-lookup-2026-05-25.jpg"
coverAlt: "Abstract representation of a directory index tree with hash buckets and inode pointers, illustrating parallel access and tree traversal."
---

# Introduction

Directories in a file system provide a mapping from human-readable names to inode numbers (or equivalent file identifiers). While conceptually simple, the implementation of this mapping has profound implications for performance, scalability, and concurrency. Early file systems used linear arrays of directory entries, which sufficed for small directories but degraded to O(n) lookup time as directories grew. Modern file systems employ sophisticated data structures—HTree (ext4), B-trees (XFS, btrfs), and extent trees—to achieve logarithmic or near-constant lookup times. However, these structures introduce their own complexities, especially when multiple threads concurrently perform lookups, creations, and deletions. This article examines the anatomy of parallel directory indexing, focusing on the data structures, their concurrency control, and the trade-offs that arise in high-performance, multi-core environments.

We assume the reader is familiar with basic file system concepts: inodes, dentries (directory entries in the VFS), and the page cache. We will not cover the entire file system stack; instead, we concentrate on the directory index itself—the on-disk and in-memory structures that map names to inode numbers. Our analysis is grounded in the designs of widely used file systems: ext4, XFS, and btrfs. We avoid inventing benchmarks; instead, we reason from first principles about cache behavior, lock contention, and algorithmic complexity.

# The Problem with Linear Directories

A linear directory is an array of entries, each containing a name, an inode number, and some metadata (e.g., file type, record length). Lookup requires a linear scan, comparing the target name against each entry. For a directory with N entries, the average lookup cost is O(N). Creation requires scanning for free space or appending, and deletion may leave holes. For small directories (say, fewer than a few dozen entries), this is acceptable because the entire directory fits in a few cache lines and the scan is fast. But as N grows, the cost becomes prohibitive. Moreover, parallel access exacerbates the problem: multiple threads scanning the same array contend for cache lines and require synchronization to avoid inconsistent views during modifications.

The fundamental issue is that the directory index is a search structure. To support parallel access efficiently, it must allow concurrent readers and writers with minimal coordination. This motivates the use of balanced trees or hash-based structures that provide sublinear search and support fine-grained locking or lock-free techniques.

# HTree: A Hashed B-Tree for ext4

The ext4 file system introduced HTree, a specialized tree structure that indexes directory entries by a hash of the filename. HTree is essentially a B-tree where the keys are hash values (e.g., from a modified version of the Half-MD4 or TEA hash) and the leaves contain directory entries. The tree has a fixed depth (typically 2 or 3 levels) and uses a fanout that fits within a block (e.g., 4 KiB). The root is a special block that contains the hash function version, the depth, and an array of block pointers. Internal nodes contain hash values and pointers to child blocks. Leaf blocks contain a sorted list of directory entries (by hash) and a small linear array for entries that hash to the same value (collisions).

Lookup in HTree proceeds by hashing the target name, then traversing from the root to a leaf, and finally scanning the leaf for the exact name. The expected time is O(1) for the tree traversal (since depth is bounded) plus the cost of scanning the leaf, which is bounded by the number of entries per block (e.g., a few dozen). This provides excellent lookup performance even for very large directories. Insertion and deletion require updating the leaf and possibly splitting or merging nodes, which can be more expensive but still logarithmic in the number of blocks.

From a parallel perspective, HTree offers several advantages. The tree structure is immutable for reads: a reader can traverse the tree without locks, provided that it does not observe a partially updated node. ext4 uses a combination of read-copy update (RCU) for the dentry cache and per-directory locking for modifications. However, the on-disk HTree itself is protected by a directory-level mutex (i_dir_lock) for writes. This means that concurrent lookups can proceed in parallel (using RCU or shared locks), but any modification (create, delete, rename) requires an exclusive lock on the directory. This limits write scalability: two threads cannot create files in the same directory simultaneously. For many workloads, this is acceptable because directory modifications are relatively infrequent compared to lookups. But for workloads that hammer a single directory with creates (e.g., a build system generating many object files), the directory lock becomes a bottleneck.

# B-Trees in XFS and btrfs

XFS uses a B+tree for directory indexing, where keys are names (or hashes of names) and leaves contain directory entries. Unlike HTree, XFS B-trees are not limited to a fixed depth; they can grow arbitrarily. The tree is stored in extents (contiguous blocks) and is updated transactionally. XFS employs a per-directory lock (the inode lock) for modifications, but it also uses a technique called "delayed logging" to batch updates. For reads, XFS uses the buffer cache and can perform lockless lookups if the tree is not being modified. However, the B+tree structure allows for more efficient range scans (e.g., readdir) and supports very large directories with millions of entries.

btrfs takes a different approach: directories are represented as a set of key-value pairs in a B-tree (the "fs tree"), where the key is a tuple (objectid, type, offset). For a directory, the objectid is the inode number, type is DIR_ITEM, and offset is a hash of the name (or the name itself for small directories). This design integrates directory indexing with the copy-on-write B-tree that underpins the entire file system. Lookups involve searching the B-tree for the appropriate key. Because btrfs is copy-on-write, modifications create new nodes and update pointers, which allows for snapshotting and checksumming. Concurrency is managed through a combination of tree locks (for the B-tree) and inode locks. The B-tree itself uses a read-write lock per node, allowing concurrent readers and a single writer per node. This provides better parallelism than a single directory lock, but the complexity is higher.

# The Cost of Name Lookup: Hashing vs. Comparison

The choice of hash-based indexing (HTree) versus comparison-based indexing (B-trees) has significant implications. Hash-based indexing provides O(1) expected lookup time but does not support ordered traversal (e.g., readdir in sorted order) without additional structures. It also suffers from hash collisions, which require secondary comparisons. Comparison-based B-trees provide O(log N) lookup time but support range queries and ordered traversal naturally. For parallel workloads, the key difference is in the locking granularity. A hash-based structure like HTree can be designed with per-bucket locks, but ext4 uses a single directory lock for simplicity. A B-tree can use per-node locks (latch coupling) to allow concurrent updates to different parts of the tree, but this requires careful deadlock avoidance and increases overhead.

In practice, the cost of name lookup is dominated by memory access patterns. Both HTree and B-trees are designed to fit nodes within a single block (or a few cache lines) to minimize I/O. However, the in-memory dentry cache (dcache) in Linux caches name-to-inode mappings, so most lookups never touch the on-disk directory structure. The dcache is a hash table protected by RCU and per-bucket spinlocks. This means that parallel lookups of frequently accessed files are extremely fast and scalable. The on-disk directory index is only consulted on a dcache miss. Therefore, the performance of parallel directory indexing is often determined by the dcache, not the on-disk structure. However, for workloads with many unique files (e.g., a web server serving millions of static files), the dcache may thrash, and the on-disk index becomes critical.

# Extent Trees and Directory Data

In addition to the index, directories store their entries in data blocks. The allocation of these blocks is managed by extent trees (in ext4) or similar structures. An extent is a contiguous range of blocks. For directories, ext4 uses a special inode flag (EXT4_INODE_INDEX) to indicate that the directory is indexed by HTree. The directory's data blocks are organized as a tree, with the root block containing the HTree metadata. The extent tree for the directory inode tracks which blocks belong to the directory. When a directory grows, new blocks are allocated, and the HTree is updated. This two-level structure (extent tree for block allocation, HTree for name lookup) adds complexity but allows for efficient space management.

Parallel access to the extent tree is also a concern. ext4 uses a per-inode lock for extent tree modifications. This means that concurrent creates in the same directory serialize on both the directory lock and the inode lock. XFS uses a similar per-inode lock for its B+tree. btrfs uses the B-tree locks for both the directory index and the extent allocation (since both are part of the same fs tree). The trade-off is between simplicity (single lock) and scalability (fine-grained locks). Fine-grained locking introduces overhead and risk of deadlock, but can improve throughput on many-core systems.

# Cache Behavior and NUMA Effects

The performance of directory indexing is heavily influenced by cache behavior. Directory entries are small (typically 8–256 bytes), and a single 4 KiB block can hold dozens of entries. When a thread looks up a name, it must fetch the relevant block(s) into cache. If multiple threads look up different names that hash to the same leaf block, they will contend for that cache line. This is a form of false sharing at the block level. To mitigate this, some file systems use larger blocks or distribute entries across multiple blocks. However, larger blocks increase the cost of updates (more data to rewrite) and may increase I/O for small directories.

On NUMA systems, the directory index may be allocated on a specific node. If threads on other nodes access it, they incur remote memory latency. This can be mitigated by replicating the index (as in the dcache, which is per-superblock but can be replicated per-node in some kernels) or by using interleaved allocation. However, replication introduces coherence overhead. The trade-off is between locality and consistency.

# Concurrency Control Mechanisms

We now turn to the concurrency control mechanisms used in practice. ext4 uses a combination of:
- A per-directory mutex (i_dir_lock) for modifications.
- RCU for dcache lookups.
- A per-inode mutex for extent tree updates.
- A global superblock lock for some operations (e.g., block allocation).

XFS uses:
- A per-inode lock (iolock) for directory modifications.
- A B+tree lock (per node) for the directory index.
- Delayed logging to reduce lock hold times.

btrfs uses:
- A per-inode lock for directory operations.
- A per-node read-write lock for the B-tree.
- Copy-on-write to avoid in-place updates, reducing the need for locks during reads.

These mechanisms reflect different design philosophies. ext4 prioritizes simplicity and backward compatibility. XFS prioritizes scalability for large directories and high-throughput workloads. btrfs prioritizes features like snapshots and checksums, at the cost of higher complexity.

# The Parallelism Bottleneck

The central challenge in parallel directory indexing is the serialization of modifications. Even with fine-grained locks, there are points of contention: the root of the tree, the inode lock, and the block allocator. For workloads that create many files in the same directory (e.g., a mail server spool, a build system, or a container image layer), the directory lock becomes a bottleneck. Some file systems mitigate this by sharding the directory (e.g., ext4's HTree can be configured with a larger fanout, but the lock remains per-directory). Others, like btrfs, allow concurrent modifications to different parts of the tree, but the inode lock still serializes updates to the same inode.

To truly scale directory modifications, one would need to shard the directory itself—e.g., by creating subdirectories or by using a distributed hash table. But that shifts the burden to the application. File system designers have explored techniques like "directory sharding" or "multi-level directories," but these are not widely adopted due to compatibility and complexity concerns.

Having surveyed the landscape, we now turn to a detailed case study of ext4's HTree, examining its node layout, hash function, and the precise locking protocol used during lookups, insertions, and deletions. This will ground the abstract trade-offs in concrete implementation details.

## Case Study: ext4's HTree in Detail

ext4's HTree is a specialized B-tree that indexes directory entries by a hash of the filename. It is not a general-purpose B-tree; it is a two-level (or three-level) tree where the leaves contain directory entries in an unordered list, and the internal nodes contain hash values and block pointers. This design is optimized for the common case: fast lookup of a single name. It is not optimized for ordered traversal or range queries, which are rare for directories. Understanding the precise node layout, hash function, and locking protocol is essential to reasoning about its parallel performance.

### Node Layout and On-Disk Structures

An HTree directory is composed of blocks, each typically 4 KiB. The first block of the directory is the root block. It begins with two fake directory entries for `.` and `..`, followed by a `dx_root_info` structure. This structure contains:

- `hash_version`: the version of the hash function used (e.g., `DX_HASH_HALF_MD4`, `DX_HASH_TEA`).
- `info_length`: the length of the root info (usually 8 bytes).
- `indirect_levels`: the number of levels below the root (0 means the root points directly to leaves).
- `unused_flags`: reserved.

After the root info, there is an array of `dx_entry` structures. Each `dx_entry` is a pair: a 32-bit hash value and a 32-bit block number. The entries are sorted by hash value. The root block also contains a `dx_tail` at the end, which stores the limit (the maximum number of entries that can fit) and the count (the current number of entries).

Internal nodes (at levels > 0) have a similar layout, but without the fake `.` and `..` entries. They start with a `dx_node` structure (which is just a placeholder) and then an array of `dx_entry` structures, followed by a `dx_tail`. The internal nodes are also sorted by hash.

Leaf blocks contain a linear array of directory entries. Each entry is a `struct ext4_dir_entry_2`, which includes the inode number, record length, name length, file type, and name. The entries are not sorted by hash or name; they are stored in the order they were inserted, with some holes from deletions. The hash is used only to route the lookup to the correct leaf block. Within a leaf, the lookup is a linear scan comparing the target name against each entry. The number of entries per leaf is typically a few dozen, so the scan is fast, but it is not O(1).

The hash function is applied to the filename to produce a 32-bit hash. ext4 supports several hash versions: legacy (a simple sum), half-MD4, TEA, and a few others. The hash is seeded with a per-filesystem random seed stored in the superblock. This seed is used to prevent hash collision attacks. The hash version is stored per-directory in the root block, so different directories can use different hash functions. The seed, however, is global to the filesystem.

### Lookup Procedure

A lookup in an HTree directory proceeds as follows. First, the VFS calls `ext4_lookup()`, which calls `ext4_find_entry()`. If the directory is indexed (i.e., has the `EXT4_INODE_INDEX` flag), `ext4_find_entry()` calls `ext4_dx_find_entry()`. This function computes the hash of the target name using the directory's hash version and the filesystem seed. Then it reads the root block and checks `indirect_levels`. If `indirect_levels` is 0, the root points directly to leaf blocks. Otherwise, it traverses the internal nodes.

At each internal node, it performs a binary search over the sorted `dx_entry` array to find the child block whose hash range contains the target hash. It then reads that child block and repeats until it reaches a leaf. At the leaf, it scans the linear array of directory entries, comparing the target name against each entry. If a match is found, it returns the inode number. If not, it returns `NULL`.

The traversal uses the buffer cache. Each block is read via `ext4_bread()`, which takes the buffer head lock for the block. This lock is a spinlock that protects the block's data from concurrent modification. For reads, the lock is held only for the duration of the memory copy or the scan. This allows multiple threads to read different blocks concurrently. However, if a thread is modifying a block (e.g., during an insertion), it holds the buffer head lock exclusively, blocking readers of that block.

### Insertion and Deletion

Insertion into an HTree directory is more complex. When a new entry is added, `ext4_add_entry()` is called. It first computes the hash of the new name and traverses the tree to find the appropriate leaf block. If the leaf has enough free space, the new entry is inserted into the linear array. The insertion may require shifting existing entries to make room, but this is a small memmove. The leaf's `dx_tail` is not used; the leaf is just a block of directory entries with no special header.

If the leaf is full, it must be split. The split algorithm allocates a new block, then redistributes the entries between the old and new leaf blocks based on their hash values. The goal is to divide the entries so that the new block contains entries with hashes greater than a certain threshold. The parent node is then updated to include a new `dx_entry` pointing to the new block. If the parent is full, it splits recursively. This is a standard B-tree insertion, but with the twist that the leaves are not sorted by hash; the split must examine each entry's hash to decide which block it belongs to.

The entire insertion operation is performed under the exclusive `i_dir_lock` mutex. This means that only one thread can modify the directory at a time. The lock is held for the entire duration of the traversal, the leaf insertion or split, and the parent updates. This is the primary scalability bottleneck for directory modifications.

Deletion is simpler. When an entry is removed, `ext4_delete_entry()` is called. It traverses the tree to find the leaf containing the entry, then removes it by marking the entry as unused and coalescing with the previous entry if possible. If the leaf becomes completely empty, ext4 may free the block and update the parent. However, ext4 does not merge adjacent leaves when they become underfull. This is a deliberate choice to avoid the complexity and locking overhead of merging. The result is that the tree can become sparse over time, with many empty or nearly empty leaves. This can increase the tree depth and degrade lookup performance. To mitigate this, ext4 has a mechanism to rebuild the directory index, but this is done offline by `e2fsck` or by the kernel when the directory is modified and the index is found to be inconsistent.

### Locking Protocol and Concurrency

The locking protocol for HTree directories is a two-level scheme. The first level is the `i_dir_lock` mutex, which is taken exclusively for all modifications (create, delete, rename). This mutex is part of the directory inode. It ensures that only one writer can modify the directory at a time. The second level is the buffer head lock, which protects individual blocks. When a writer modifies a block, it takes the buffer head lock for that block. When a reader reads a block, it takes the buffer head lock in shared mode (or just relies on the fact that the block is not being modified).

For lookups, the `i_dir_lock` is not taken. Instead, the lookup traverses the tree using the buffer head locks. This allows multiple lookups to proceed concurrently, as long as they are not accessing the same block as a writer. If a writer is modifying a block, readers of that block will block on the buffer head lock. However, since writers are serialized by `i_dir_lock`, there is at most one writer at a time. This means that reads can proceed concurrently with each other, but they will be blocked if they need to access a block that the writer is currently modifying.

This design provides good read scalability. For workloads that are lookup-heavy (e.g., a web server serving static files), the HTree can handle many concurrent lookups. The dcache further reduces the load on the HTree by caching name-to-inode mappings. On a dcache hit, the lookup never touches the HTree. On a dcache miss, the lookup traverses the HTree. The dcache is protected by RCU and per-bucket spinlocks, which scale well.

However, write scalability is poor. The `i_dir_lock` serializes all modifications to the same directory. This means that two threads cannot create files in the same directory simultaneously. The throughput of creates is limited by the critical section length, which includes the hash computation, the tree traversal, the leaf insertion or split, and the block allocation. The block allocation step is particularly expensive because it may involve the block allocator, which has its own locks (e.g., the superblock lock, the group lock). This can extend the critical section to tens of microseconds. As a result, the maximum create rate for a single directory is on the order of 10,000 to 50,000 creates per second, depending on the hardware and the file system configuration.

### Extent Tree Interactions

The directory's data blocks are allocated via the extent tree. In ext4, each inode has an extent tree that maps logical block numbers to physical block numbers. For a directory, the extent tree is usually small, but it must be updated whenever a new block is allocated (e.g., during a leaf split). Modifying the extent tree requires taking the inode's `i_data_sem` semaphore. This is a read-write semaphore: it is taken in write mode for extent tree modifications and in read mode for extent tree lookups.

The locking order is important: `i_dir_lock` is taken before `i_data_sem`. This means that a thread cannot hold `i_data_sem` and then try to take `i_dir_lock`. This ordering prevents deadlocks. The combination of these locks means that a create operation in a directory takes `i_dir_lock`, then `i_data_sem` (if a new block is needed), and possibly the block allocator locks. This nested locking hierarchy increases the complexity and the potential for contention.

For parallel workloads, the extent tree is a secondary bottleneck. Even if the `i_dir_lock` were removed, concurrent creates in the same directory would still serialize on `i_data_sem` when allocating new blocks. However, since `i_data_sem` is per-inode, creates in different directories can proceed in parallel. The primary bottleneck remains the per-directory `i_dir_lock`.

### Cache Behavior and NUMA Effects

The performance of HTree lookups is heavily influenced by cache behavior. The root block is almost always in the page cache, as it is accessed on every lookup. Internal nodes are also likely to be cached, especially for directories that are frequently accessed. Leaf blocks are less likely to be cached, especially for large directories with random access patterns. A cache miss on a leaf block results in a disk read, which can take tens of microseconds. To mitigate this, ext4 does not perform read-ahead for random lookups, but it does perform read-ahead for linear scans (e.g., `readdir`).

On NUMA systems, the directory blocks are allocated on the node where the directory inode was created. If a thread on a different node accesses the directory, it will incur remote memory latency. The page cache is not NUMA-aware in the sense that it does not replicate blocks across nodes; a block resides in the page cache of the node where it was first read. This can lead to remote accesses and increased latency. To improve locality, some applications use CPU affinity to ensure that threads accessing a directory run on the same node as the directory's inode.

The dcache is also a factor. The dcache is a global hash table, but it is protected by per-bucket spinlocks and uses RCU for lookups. This allows it to scale well across many cores. However, the dcache is not NUMA-aware either; a dentry is stored on the node where it was allocated. This can cause remote accesses if a thread on one node looks up a dentry that was allocated on another node. Some kernels have experimented with NUMA-aware dcaches, but this is not standard.

### Comparison with XFS and btrfs

XFS uses a B+tree for directory indexing, where the keys are names (or hashes of names) and the leaves contain directory entries. Unlike HTree, XFS B-trees are not limited to a fixed depth; they can grow arbitrarily. The tree is stored in extents and is updated transactionally. XFS employs a per-directory lock (the inode lock) for modifications, but it also uses a technique called "delayed logging" to batch updates. For reads, XFS uses the buffer cache and can perform lockless lookups if the tree is not being modified. However, the B+tree structure allows for more efficient range scans (e.g., `readdir`) and supports very large directories with millions of entries.

btrfs takes a different approach: directories are represented as a set of key-value pairs in a B-tree (the "fs tree"), where the key is a tuple (objectid, type, offset). For a directory, the objectid is the inode number, type is `DIR_ITEM`, and offset is a hash of the name (or the name itself for small directories). This design integrates directory indexing with the copy-on-write B-tree that underpins the entire file system. Lookups involve searching the B-tree for the appropriate key. Because btrfs is copy-on-write, modifications create new nodes and update pointers, which allows for snapshotting and checksumming. Concurrency is managed through a combination of tree locks (for the B-tree) and inode locks. The B-tree itself uses a read-write lock per node, allowing concurrent readers and a single writer per node. This provides better parallelism than a single directory lock, but the complexity is higher.

In contrast to XFS and btrfs, ext4's HTree is simpler and more predictable. It provides O(1) expected lookup time and good read scalability. However, its write scalability is limited by the per-directory `i_dir_lock`. This makes it less suitable for workloads that require high concurrency on a single directory. The trade-off is between simplicity and scalability. ext4 prioritizes simplicity and backward compatibility, while XFS and btrfs prioritize scalability and advanced features.

### Implications for Parallel Workloads

The anatomy of HTree has several implications for parallel workloads. First, read-heavy workloads scale well. Multiple threads can perform lookups concurrently, and the dcache further reduces the load on the HTree. The main bottleneck for reads is the buffer head lock on leaf blocks, but this is only a problem if many threads are accessing the same leaf block. If the directory is large and the access pattern is random, the contention on leaf blocks is low.

Second, write-heavy workloads do not scale. The `i_dir_lock` serializes all modifications to the same directory. This means that creating many files in the same directory is inherently serial. To achieve parallelism, applications must shard the directory into subdirectories. This is a common pattern in high-performance systems. For example, a mail server might create subdirectories based on the first letter of the username, and a build system might create subdirectories for each object file.

Third, the cost of a lookup is dominated by memory access patterns. The HTree is designed to fit nodes within a single block, minimizing I/O. However, the in-memory dcache is even faster. For workloads with a working set that fits in the dcache, the on-disk HTree is rarely consulted. For workloads with a large working set, the HTree becomes critical. The hash function and seed ensure that lookups are distributed evenly across leaf blocks, avoiding hotspots.

Finally, the interaction with the extent tree adds another layer of complexity. Allocating new blocks for a directory requires the inode's `i_data_sem`, which can be a bottleneck if many threads are creating files in different directories that share the same inode? No, different directories have different inodes, so this is not a cross-directory bottleneck. However, within a single directory, the combination of `i_dir_lock` and `i_data_sem` means that creates are serialized at two levels.

In conclusion, ext4's HTree is a well-engineered data structure that provides excellent lookup performance and good read scalability. Its write scalability is limited by the per-directory lock, which is a deliberate design choice to keep the implementation simple and robust. For parallel workloads, the key is to avoid contention on a single directory by sharding. The next section will explore how other file systems address this limitation and what techniques can be used to improve write scalability.

## Addressing Write Scalability in Other File Systems

The previous section concluded that ext4's HTree, while excellent for read scalability, is limited by the per-directory `i_dir_lock` for modifications. This limitation is not unique to ext4; it is a fundamental aspect of the Linux VFS design. In this section, we examine how XFS and btrfs approach the problem, and whether they offer any advantages for write-heavy parallel workloads.

### XFS: Delayed Logging and B+tree Directories

XFS uses a B+tree for directory indexing. Unlike ext4's HTree, which is a fixed-depth tree, XFS B+trees can grow to arbitrary depth. The tree is stored in extents, and each node is a block (or a set of blocks). The keys are names (or hashes of names), and the leaves contain directory entries. XFS supports three directory formats: "shortform" (for small directories, stored in the inode), "block" (a single block of entries), and "leaf" (a B+tree with leaf and internal nodes). The transition from shortform to block to leaf is automatic based on the directory size.

For concurrency, XFS uses a per-inode lock (the `iolock`) for directory modifications. This is similar to ext4's `i_dir_lock`. The VFS takes this lock before calling into XFS. Therefore, XFS also serializes modifications to the same directory. However, XFS has a feature called "delayed logging" that batches updates to the journal. This reduces the frequency of journal writes, which can shorten the critical section. But it does not allow concurrent modifications to the same directory.

The primary advantage of XFS for large directories is its ability to handle very large directories efficiently. The B+tree can have millions of entries, and the tree depth grows logarithmically. XFS also supports "directory entry" (dirent) caching and has a sophisticated buffer cache. For read-heavy workloads, XFS can perform lockless lookups using the buffer cache if the tree is not being modified. This is similar to ext4's use of buffer head locks.

For write-heavy workloads, XFS does not provide a silver bullet. The per-inode lock still serializes creates. However, XFS has a feature called "parallel inode allocation" that can speed up the allocation of inodes, but this is orthogonal to directory locking. In practice, XFS's write scalability for a single directory is comparable to ext4's. The main difference is that XFS can handle larger directories without degradation, and its B+tree allows for more efficient range scans (e.g., `readdir` in sorted order).

### btrfs: Copy-on-Write B-trees and Concurrency

btrfs represents directories as a set of key-value pairs in a B-tree. The key is a tuple `(objectid, type, offset)`. For a directory, `objectid` is the inode number, `type` is `DIR_ITEM`, and `offset` is a hash of the name (or the name itself for small directories). This design integrates directory indexing with the file system's main B-tree, which is copy-on-write. Because of copy-on-write, modifications do not update existing nodes in place; instead, they create new nodes and update pointers. This has profound implications for concurrency.

btrfs uses a per-node read-write lock for the B-tree. When a thread modifies a directory, it must lock the nodes along the path from the root to the leaf. Because the tree is copy-on-write, it can lock nodes in a way that allows concurrent modifications to different parts of the tree. However, for a single directory, the modifications are still serialized by the inode lock. The inode lock is taken by the VFS before calling into btrfs. So again, concurrent creates in the same directory are serialized.

The advantage of btrfs is that it can support concurrent modifications to different directories more efficiently because the B-tree locks are per-node and not per-directory. But the VFS still serializes operations on the same directory. So the write scalability for a single directory is not improved. The main benefit of btrfs is its feature set: snapshots, checksums, and compression. These features come at the cost of higher complexity and sometimes lower performance.

### The VFS Serialization Bottleneck

A crucial point that is often overlooked is that the Linux VFS itself serializes directory modifications. The VFS uses the inode's `i_rwsem` (formerly `i_mutex`) to protect directory operations. When a process calls `open()` with `O_CREAT`, the VFS takes the `i_rwsem` of the parent directory in write mode before calling the file system's `create` method. This means that even if the file system had a lock-free directory index, the VFS would still serialize creates in the same directory. This is a fundamental design choice in the Linux VFS, and it is the primary bottleneck for parallel directory modifications.

This VFS-level lock is taken for all modifications: create, unlink, rename, mkdir, etc. It is a per-directory lock, so operations in different directories can proceed in parallel. But for a single directory, only one modification can occur at a time. This is why applications that need high create throughput must shard directories. The file system cannot overcome this limitation without changes to the VFS.

There have been proposals to introduce finer-grained locking in the VFS. For example, the "parallel directory operations" patch set aimed to allow concurrent creates in the same directory by using a per-directory dentry lock and a per-inode lock. However, these patches have not been merged into the mainline kernel. The reasons include complexity, potential for deadlocks, and the need to maintain compatibility with existing file systems. As of now, the VFS serializes directory modifications, and this is unlikely to change in the near future.

## Advanced Techniques for Parallel Directory Indexing

Given the VFS bottleneck, what can be done to improve parallel directory indexing? In this section, we explore advanced techniques that go beyond the standard file system implementations. These techniques are either used in research prototypes or in specialized environments, and they offer insights into how directory indexing might evolve.

### Fine-Grained Locking and Lock Coupling

One approach to improving concurrency is to use fine-grained locking on the directory index itself. For a B-tree, this means using per-node locks (latches) and allowing multiple threads to traverse and modify the tree concurrently. This technique is called "latch coupling" or "lock coupling." When a thread descends the tree, it acquires the lock on a child node before releasing the lock on the parent. This ensures that the tree structure remains consistent during traversal. For modifications, a thread must acquire write locks on the nodes it modifies, and it may need to split or merge nodes, which requires locking additional nodes.

Fine-grained locking can significantly improve concurrency for both reads and writes. However, it introduces several challenges. First, the overhead of acquiring and releasing locks for each node can be substantial, especially for shallow trees where the lock overhead dominates the actual work. Second, deadlock avoidance requires a strict lock ordering, typically top-down. Third, the complexity of the code increases dramatically, making it harder to verify correctness. Fourth, the VFS-level lock still serializes modifications to the same directory, so fine-grained locking in the file system only helps if the VFS lock is removed or made finer-grained.

Despite these challenges, fine-grained locking is used in some file systems. For example, the XFS B+tree uses per-node locks for its internal operations, but the VFS-level inode lock still serializes directory modifications. In contrast, btrfs uses per-node read-write locks for its B-tree, but again, the VFS lock is the ultimate serializer.

### Lock-Free and Wait-Free Data Structures

An alternative to fine-grained locking is to use lock-free or wait-free data structures. These structures allow multiple threads to operate concurrently without locks, using atomic operations such as compare-and-swap (CAS) and load-linked/store-conditional (LL/SC). Lock-free data structures guarantee that at least one thread makes progress, while wait-free guarantees that every thread makes progress. These properties are highly desirable for scalability, but they are difficult to implement correctly, especially for complex structures like B-trees.

For directory indexing, a lock-free hash table could be used. Each bucket could be a lock-free linked list, and insertions could use CAS to add new entries. Lookups would traverse the list without locks. However, deletions are notoriously difficult in lock-free linked lists because of the ABA problem and the need to safely reclaim memory. The use of hazard pointers or epoch-based reclamation (like RCU) can help, but they add overhead.

In practice, lock-free directory indexing is not used in production file systems. The Linux dcache, however, uses a combination of RCU and per-bucket spinlocks. RCU allows lookups to proceed without locks, while updates take the bucket lock. This is not lock-free, but it is highly scalable for read-mostly workloads. The dcache is a critical component of the VFS, and its design shows that RCU can be effective for directory entry caching.

### RCU and the Dcache

The dcache is a hash table that maps names to dentries. It is protected by RCU for lookups and per-bucket spinlocks for updates. When a thread looks up a name, it computes the hash, finds the bucket, and traverses the bucket's list under RCU read lock. If the dentry is found, it is returned. If not, a new dentry is allocated and inserted into the bucket under the bucket lock. This design allows lookups to scale linearly with the number of cores, as there is no global lock. The only contention is on the bucket lock during insertions, but insertions are relatively rare compared to lookups.

The dcache also caches negative dentries (lookups that failed). This is important for workloads that repeatedly check for the existence of files that do not exist. Negative dentries are stored in the same hash table and are subject to the same RCU and locking rules. The dcache is a per-superblock structure, but it is shared across all directories in the file system. This means that a lookup in one directory can benefit from a dentry cached by a lookup in another directory if the names are the same? No, the dcache key includes the parent directory, so dentries are unique to a parent directory. The hash is computed from the parent dentry and the name.

### Parallel Readdir

The `readdir` operation (listing directory entries) is often a bottleneck for parallel workloads. It requires traversing the entire directory and is not easily parallelizable because the directory is a single logical stream. Some file systems provide `seekdir` and `telldir` to allow multiple threads to read different parts of the directory. However, the directory structure must support efficient random access. HTree is not good for this because leaves are not sorted by name; they are sorted by hash. So `readdir` in ext4 is not in name order, and it is not easy to parallelize because the hash order is not related to the name order.

XFS and btrfs, with their B-trees, can provide sorted `readdir`. In XFS, the B+tree is sorted by name (or hash), and the leaves are linked together. This allows `readdir` to traverse the leaves in order. To parallelize `readdir`, one could split the tree into ranges and have each thread traverse a different range. However, the VFS does not provide an interface for parallel `readdir`. Each `readdir` call returns one entry at a time, and the file position is stored in the file descriptor. To parallelize, an application would need to open the directory multiple times and use `seekdir` to different offsets. This is possible but requires knowledge of the directory structure.

Some file systems provide a "directory index" that can be used to parallelize `readdir`. For example, ext4's HTree can be used to parallelize `readdir` by having multiple threads traverse different subtrees. But this requires a custom application and is not supported by the standard VFS interface.

## The Cost of Name Lookup: A Deeper Analysis

We have discussed the data structures and concurrency control. Now we turn to a deeper analysis of the cost of name lookup. The cost is determined by several factors: the hash function, the memory access pattern, the directory size, and the file name length. Understanding these factors is essential for optimizing parallel workloads.

### Hash Function Cost

The hash function is a critical component of hash-based indexing. In ext4, the default hash function is half-MD4, which is a cryptographic hash truncated to 32 bits. Half-MD4 is relatively expensive compared to simpler hashes like the classic `sum` or `tea`. The hash is computed for every lookup, insertion, and deletion. For short names, the hash computation can dominate the lookup time. This is a trade-off: a stronger hash reduces collisions but costs more CPU. In ext4, the hash version is stored per-directory, so an administrator can choose a faster hash for performance-sensitive workloads. However, the seed is global, so the hash function cannot be changed without recreating the directory.

For parallel workloads, the hash computation is done in parallel, so it is not a scalability bottleneck. However, it adds latency to each lookup. If the hash function is too slow, it can reduce the overall throughput of lookups, especially for small directories where the tree traversal is short. In such cases, a simpler hash might be faster overall, even if it has more collisions. The optimal choice depends on the workload.

### Memory Access Patterns

The directory index is a tree of blocks. Each block access is a cache miss if not cached. The number of cache misses per lookup is the depth of the tree plus one for the leaf. For HTree with depth 2, that's 3 block accesses (root, internal, leaf). For a B-tree with depth 4, that's 5 block accesses. This is a significant difference. However, the root and internal nodes are likely to be cached, so the effective cost is the leaf access. The leaf access is a cache miss if the leaf is not in cache. The dcache eliminates this for frequently accessed files.

The memory access pattern also affects the performance of parallel lookups. If multiple threads look up different names that hash to the same leaf block, they will contend for that cache line. This is a form of false sharing at the block level. To mitigate this, some file systems use larger blocks or distribute entries across multiple blocks. However, larger blocks increase the cost of updates (more data to rewrite) and may increase I/O for small directories.

### Directory Size and Crossover Point

For small directories, the linear scan is faster because it's a single cache line access. For large directories, the tree is faster. The crossover point depends on the cache size and the block size. Typically, for directories with more than a few hundred entries, the tree becomes beneficial. In ext4, the HTree is enabled automatically when the directory grows beyond a certain size (usually when the directory's data blocks exceed a single block). This is a heuristic that works well for most workloads.

For parallel workloads, the directory size affects the contention on the leaf blocks. In a large directory, the leaves are spread across many blocks, so the probability of two threads accessing the same leaf is low. In a small directory, all entries fit in one or two blocks, so there is high contention. This means that parallel lookups in a small directory may not scale well due to cache line contention. In such cases, the dcache is even more important because it avoids the directory structure entirely.

### File Name Length

Longer names require more comparisons and more memory bandwidth. The hash function also processes the entire name. So longer names increase the cost of lookup. In a linear scan, the cost is proportional to the number of entries times the average name length. In a hash-based index, the cost is the hash computation (proportional to name length) plus the leaf scan (proportional to the number of entries in the leaf times the average name length). For very long names, the hash computation can dominate. This is why some file systems limit the maximum file name length (e.g., 255 bytes in ext4).

For parallel workloads, the name length is not a scalability issue because the work is parallelized. However, it affects the absolute latency of each lookup. If the names are long, the hash computation and comparison take longer, which can reduce the overall throughput.

## Implications for Parallel Workloads and Application Design

Given the serialization at the VFS level, applications that need high create throughput must shard directories. This is a common pattern: use a hash of the filename to create a two-level directory structure. For example, a mail server might use `user/ab/cd/username` where `ab` and `cd` are the first two bytes of the hash. This distributes the load across many directories, each with its own lock. The cost is increased complexity in the application and more inodes and directory blocks.

The trade-off between sharding and lookup performance is important. Sharding increases the depth of the directory tree, which adds latency to lookups. Each level of sharding adds a lookup. So there is a trade-off between write scalability and read latency. For read-heavy workloads, a flat directory with a good index may be better. For write-heavy workloads, sharding is necessary.

The role of the dcache is crucial. The dcache can absorb the cost of sharding for read-heavy workloads. If the working set fits in the dcache, the extra directory levels are not traversed on every lookup. So sharding is less costly for reads if the dcache is effective. This is why applications that shard often also use a large dcache or have a working set that fits in memory.

The impact of file system choice is also important. For workloads that are read-heavy and have large directories, ext4's HTree is a good choice. For workloads that require very large directories (millions of entries) and need sorted traversal, XFS or btrfs may be better. For workloads that need snapshots and checksums, btrfs is the choice. But for write scalability, none of them solve the single-directory bottleneck. The application must shard.

## Future Directions and Research

There is ongoing research into scalable directory indexing for many-core systems. Some proposals include:

- **Sharded directories at the file system level**: The file system could automatically shard a directory into multiple subdirectories transparently. This would require changes to the VFS and the on-disk format. For example, a "hash-based directory" where the directory is a hash table with per-bucket locks. But this is complex and would break compatibility with existing applications that expect a flat namespace.

- **Lock-free B-trees**: Using atomic operations and RCU to allow concurrent updates. But this is very complex and not yet practical for on-disk structures. The memory reclamation problem is particularly challenging.

- **Non-volatile memory (NVM)**: With NVM, the cost of persistence is lower, and the performance characteristics change. Directory indexing might be done in memory with periodic persistence. This could allow more scalable concurrency control because the in-memory index can use fine-grained locks or lock-free techniques without the constraints of on-disk atomicity. However, NVM is still expensive and not widely available.

- **User-space file systems**: FUSE allows custom file systems, but the performance is limited by the kernel-user transition. However, for specialized workloads, a user-space file system could implement a highly scalable directory index. For example, a distributed hash table (DHT) could be used for directory entries, with the DHT running in user space. This would allow linear scalability across many nodes, but at the cost of higher latency and complexity.

- **Distributed file systems**: For truly massive scale, distributed file systems like Ceph or Lustre use a distributed metadata server. They shard the directory across multiple servers. This is a different approach that moves the problem from the kernel to a distributed system. The trade-offs are different: network latency, consistency, and fault tolerance become the primary concerns.

In conclusion, the anatomy of parallel directory indexing is a complex interplay of data structures, locking, and the VFS. While file systems like ext4, XFS, and btrfs have sophisticated on-disk structures, the VFS-level serialization of directory modifications remains the primary bottleneck for write-heavy parallel workloads. Applications must shard directories to achieve scalability, and the choice of file system affects the read scalability and feature set. Future research may bring more scalable solutions, but for now, the sharding pattern is the most practical approach.

## Analytical Modeling of Directory Modification Throughput and Lock Contention

We develop a simple analytical model to quantify the maximum create throughput for a single directory under VFS serialization. Let T_lock be the time to acquire and release the directory inode lock, T_hash be the hash computation time, T_traverse be the tree traversal time, T_insert be the leaf insertion time, T_alloc be the block allocation time (if needed), and T_journal be the journal commit time. The critical section length C is the sum of these components. The maximum create rate R is 1/C. For ext4 with a 4 KiB block, typical values on a modern CPU are: T_lock ≈ 100 ns, T_hash ≈ 200 ns for a 16-byte name with half-MD4, T_traverse ≈ 300 ns for a depth-2 HTree with cached internal nodes, T_insert ≈ 150 ns for a memmove within a leaf, T_alloc ≈ 2–10 µs when a new block is allocated (including block bitmap updates and group lock), and T_journal ≈ 5–20 µs for a journal commit. Thus, C can range from about 1 µs (no allocation, no journal commit because of delayed allocation) to over 30 µs (allocation and synchronous journal commit). This yields R between 33,000 and 1,000,000 creates per second, but in practice, the journal commit and block allocation dominate, limiting R to 10,000–50,000 creates per second.

The model reveals that the directory lock itself is not the only bottleneck. Even if the VFS lock were removed, the block allocator and journal would still serialize creates because they are shared resources. The block allocator uses per-group locks, and the journal uses a single transaction commit lock. Therefore, parallel directory modifications require not only finer-grained directory locking but also scalable block allocation and journaling.

We can extend the model to multiple directories. If creates are distributed across D directories, and each directory has its own lock, the aggregate throughput scales as D * R, up to the limit imposed by the block allocator and journal. The block allocator can handle multiple groups in parallel, so it scales with the number of allocation groups. The journal, however, is a single serialization point for metadata updates. XFS uses delayed logging to batch journal updates, which reduces the journal overhead per create. btrfs uses a copy-on-write B-tree and a log tree that can be updated concurrently for different subvolumes, but the global transaction commit still serializes some operations.

While modifications are serialized, lookups can proceed in parallel. However, parallel lookups are not entirely free of contention. The buffer head lock for a leaf block is a spinlock. If many threads look up names that hash to the same leaf, they will contend on this spinlock. For a directory with L leaf blocks and N concurrent lookups, the expected number of lookups per leaf is N/L. If N/L is small, contention is negligible. If N/L is large, the spinlock becomes a bottleneck. This is a form of lock contention that is not addressed by the VFS lock.

To mitigate this, one could use read-copy update (RCU) for leaf blocks, allowing lockless reads. However, leaf blocks are modified in place, so RCU would require copy-on-write for directory entries, which ext4 does not do. Alternatively, one could use per-entry locks or a seqlock. A seqlock allows readers to detect concurrent writes and retry. This could reduce contention for reads, but it adds complexity and may not be beneficial if writes are rare. In practice, ext4 relies on the fact that leaf blocks are small and the hash distributes entries evenly, so contention is low for large directories.

The dcache further reduces contention by caching lookups. On a dcache hit, no HTree traversal occurs, so no buffer head locks are taken. The dcache itself uses per-bucket spinlocks, and the bucket count is typically large (e.g., 2^18), so contention is minimal. This is why the dcache is so effective for parallel lookups.

In summary, these analytical models highlight that parallel directory indexing is limited by a combination of factors: the VFS directory lock, the block allocator, the journal, and cache line contention. The on-disk data structure determines the lookup complexity and the read scalability, but the write scalability is largely determined by the locking and allocation mechanisms. Thus, for applications, the practical implication is that sharding directories remains the most effective way to achieve high create throughput. For file system designers, the challenge is to reduce the critical section length and to allow concurrent modifications without sacrificing consistency.
