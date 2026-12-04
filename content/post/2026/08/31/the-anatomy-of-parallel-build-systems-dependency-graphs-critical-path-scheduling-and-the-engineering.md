---
title: "The Anatomy of Parallel Build Systems: Dependency Graphs, Critical-Path Scheduling, and the Engineering of Incremental Rebuilds"
description: "A deep dive into the design of parallel build systems, covering dependency graph representation, scheduling heuristics, incremental rebuild correctness, and the trade-offs of remote execution and caching."
date: "2026-08-31"
author: "Leonardo Benicio"
tags: ["build systems","parallel computing","scheduling","incremental builds","dependency graphs","systems design"]
categories: ["Systems Design","Parallel Computing","Software Engineering"]
draft: false
cover: "https://cdn.lbenicio.dev/static/images/blog/the-anatomy-of-parallel-build-systems-dependency-graphs-critical-path-scheduling-and-the-engineering-2026-08-31.jpg"
coverAlt: "Abstract illustration of a parallel build system: a directed acyclic graph of actions and artifacts, with multiple worker threads executing independent nodes and a shared cache."
---

# The Anatomy of Parallel Build Systems: Dependency Graphs, Critical-Path Scheduling, and the Engineering of Incremental Rebuilds

## Introduction

Build systems are among the most pervasive parallel programs in software engineering. Every large codebase relies on one: Make, Ninja, Bazel, Buck, Gradle, or an internal system. They take a set of source files and a set of rules, and they produce binaries, libraries, and test artifacts. The apparent simplicity of "run these commands in dependency order" conceals a deep systems problem. A build system must discover dependencies, schedule work across many cores and machines, cache results, and remain correct when only a subset of inputs changes. It must do all of this while the dependency graph mutates—new files appear, generated headers are discovered mid-compilation, and toolchains change.

This article examines the engineering of parallel build systems from first principles. We will look at how build graphs are represented, how scheduling algorithms trade off latency and throughput, how incremental rebuilds use fingerprints and early cutoff, and how remote execution and caching change the design space. The goal is not to survey every build tool but to extract the recurring design decisions and their consequences. We assume the reader is comfortable with DAGs, concurrency, and basic systems programming.

## The Build Graph: Nodes, Edges, and Actions

At the heart of every build system is a directed acyclic graph. The nodes are typically *artifacts* (files) and *actions* (commands that produce artifacts). Edges represent dependencies: an action depends on its inputs, and its outputs depend on the action. This bipartite structure—artifacts and actions—is more precise than a pure file-level DAG because it captures the command that transforms inputs to outputs. For example, compiling `foo.c` with `gcc -c` is an action with input `foo.c` and output `foo.o`. Linking `foo.o` and `bar.o` into `app` is another action.

The graph is usually stored as an adjacency list: each node has a list of outgoing edges (dependents) and incoming edges (dependencies). Build systems often maintain two maps: one from artifact paths to node metadata, and one from action identifiers to action metadata. When a file changes, the system must find all transitive dependents. This is a graph traversal problem, but it is complicated by dynamic dependencies.

### Static vs. Dynamic Dependencies

Some dependencies are known before execution: a rule says `foo.o` depends on `foo.c` and `foo.h`. Others are discovered during execution. The most common example is C/C++ header inclusion. A compiler can emit a list of headers it actually read (`-MD` in GCC/Clang). The build system must then add edges from those headers to the compilation action. If a header changes later, the action must rerun. This is a *dynamic dependency*: it was not known when the action was scheduled.

Dynamic dependencies force the build system to support graph mutation during the build. The naive approach—run the compiler, parse its dependency output, and update the graph—introduces a race: another action might have already started and might depend on the newly discovered header. To handle this correctly, build systems either:

1. Over-approximate: assume every file in a directory could be a dependency, or require explicit dependency declarations. This is safe but reduces parallelism and cache hits.
2. Under-approximate and correct later: run the action, discover the true dependencies, and if a newly discovered dependency was modified after the action started, rerun the action. This is the approach used by systems that support "discovered dependencies" with a validation step.
3. Use a two-phase approach: first run a "scan" phase that extracts dependencies without full compilation (e.g., `gcc -M`), then schedule based on that. This doubles parsing work but gives a static graph.

Each choice has trade-offs. Over-approximation is simple but can cause unnecessary rebuilds. Under-approximation with rerun can waste work but maximizes parallelism. Two-phase scanning increases latency but can be more predictable.

### Graph Representation and Incremental Updates

For large monorepos, the build graph can have millions of nodes. Storing it efficiently matters. Build systems often use:

- **Interning**: strings (file paths, command lines) are interned to integer IDs to reduce memory and speed up hashing.
- **Persistent data structures**: some systems use immutable maps so that snapshots of the graph can be shared across builds.
- **Incremental topological sorting**: when edges are added, the system must detect cycles and update the topological order. Dynamic topological ordering algorithms (e.g., Pearce-Kelly) allow insertions in O(1) amortized time while maintaining a total order.

Cycle detection is critical: a cycle means the build is impossible. Since dynamic dependencies can introduce cycles (e.g., a generated header that depends on a source file that includes it), the build system must detect and report them early. Some systems allow "cycle-breaking" by requiring a fixed point: run the action, see if it stabilizes, and if not, fail.

## Scheduling: Critical Path, Work Stealing, and Resource Constraints

Once the graph is known, the build system must schedule actions onto workers. This is a DAG scheduling problem. In the general case, minimizing makespan on identical machines is NP-hard. Build systems therefore use heuristics.

### List Scheduling and Critical Path

The most common heuristic is *list scheduling*: maintain a priority queue of ready actions (all dependencies satisfied). When a worker is free, pop the highest-priority action. Priority is often based on the *critical path*—the longest path from the action to any sink in the graph. Actions on the critical path should start as early as possible because they determine the minimum possible build time. This is the classic Hu-level scheduling algorithm for trees, adapted to DAGs.

Computing the critical path requires knowing action durations. Build systems estimate durations from historical data (e.g., average runtime per action type) or use a static cost model (e.g., file size). Some systems use a simpler heuristic: prioritize actions that unlock the most dependents (highest out-degree). This approximates critical path without needing duration estimates.

### Work Stealing and Decentralized Scheduling

Centralized schedulers can become a bottleneck at high core counts. Work stealing is a decentralized alternative: each worker maintains a deque of ready actions. When a worker's deque is empty, it steals from the tail of another worker's deque. This reduces contention and improves locality (a worker tends to execute actions it just unlocked). Work stealing is particularly effective when the graph has irregular structure and action durations vary widely.

However, work stealing complicates critical-path prioritization. If each worker only sees a local subset, it may not know which action is globally most critical. Some systems combine both: a global priority queue for the critical path, and work stealing for the rest.

### Resource Constraints

Actions are not just CPU-bound. They may require:

- **Memory**: linking large binaries can consume gigabytes.
- **Licenses**: proprietary compilers or EDA tools often have limited license seats.
- **Network**: downloading dependencies or uploading artifacts.
- **GPU or specialized hardware**: ML compilations, FPGA synthesis.

A scheduler that ignores these constraints can oversubscribe resources and cause failures or thrashing. Build systems model resources as *semaphores* or *pools*. An action declares which resources it needs; the scheduler only runs it when all are available. This is a multi-dimensional bin-packing problem, but in practice, simple greedy allocation with priority ordering works well.

### Remote Execution and Heterogeneous Workers

Modern build systems (Bazel, Buck2, Gradle Enterprise) support remote execution. Actions are sent to a pool of remote workers, often in a data center. This introduces new challenges:

- **Data transfer**: inputs and outputs must be moved to and from workers. Content-addressable storage (CAS) and deduplication reduce bandwidth.
- **Sandboxing**: remote workers must run actions in isolated environments to prevent interference and ensure reproducibility.
- **Heterogeneity**: workers may have different CPU architectures, OS versions, or installed tools. The build system must either constrain actions to compatible workers or ensure that actions are hermetic (no dependence on the environment).
- **Fault tolerance**: remote workers can fail. The scheduler must detect failures and reschedule actions.

Remote execution turns the scheduling problem into a distributed systems problem. The scheduler must balance load across workers, minimize data movement (locality), and handle stragglers. Some systems use a central scheduler with a global view; others use a decentralized market-based approach.

## Incremental Rebuilds: Fingerprints, Early Cutoff, and Correctness

The defining feature of a build system is that it does not rebuild everything. It rebuilds only what is necessary. This requires determining whether an action's inputs have changed since the last execution.

### Fingerprinting Inputs

The naive approach is to compare timestamps. If any input is newer than the output, rerun the action. This is what Make does by default. Timestamps are fragile: they can be affected by clock skew, file copies, and version control operations. A more robust approach is *content hashing*: compute a cryptographic hash of every input file, the command line, environment variables, and the toolchain. If the hash matches a previous execution, the action is up-to-date.

Content hashing is more expensive (you must read every input) but it enables correct incremental builds across machines and checkouts. It also enables *early cutoff*: if an action reruns but produces an output with the same hash as before, its dependents do not need to rerun. This is crucial for deep dependency chains. For example, if you change a comment in a header, the preprocessed output may be identical, so compilation produces the same object file. Early cutoff stops the rebuild from propagating.

### Correctness: The Phantom Dependency Problem

Incremental builds are only correct if the fingerprint captures *all* inputs that affect the output. This is harder than it sounds. Consider a C compiler: the output depends on the source file, the headers, the compiler version, the compiler flags, the target architecture, and even environment variables like `CPATH` or `SOURCE_DATE_EPOCH`. If the build system does not include all of these in the fingerprint, it may incorrectly consider an action up-to-date.

These missing inputs are called *phantom dependencies*. They are a common source of "works on my machine" bugs and non-reproducible builds. To eliminate them, build systems enforce *hermeticity*: actions run in a sandbox with a controlled environment, and all inputs are explicitly declared. This is a core design principle of Bazel and similar systems. Hermetic actions are easier to cache and distribute, but they require more upfront work to declare dependencies accurately.

### The Build Cache

Once actions are fingerprinted, their outputs can be cached. A *build cache* maps a fingerprint (action key) to a set of output artifacts. If a later build encounters the same action key, it can skip execution and fetch the outputs from the cache. This is the basis of remote caching and remote execution.

Cache keys must be *collision-resistant* and *complete*. If two different actions produce the same key, the cache will return the wrong outputs. If an action's key omits an input, the cache will return stale outputs. Therefore, cache key design is a correctness-critical concern. In practice, build systems use a hierarchical hash: hash the toolchain, hash the command line, hash the input file hashes, and combine them. They also include a "cache salt" that can be bumped when the build system's semantics change.

Cache eviction is another concern. Caches are finite. LRU or LFU policies are common, but they can evict entries that are expensive to recompute. Some systems use cost-aware eviction: keep entries that took a long time to produce. Distributed caches also need consistency: if two workers produce different outputs for the same key, the cache must detect the conflict. This is usually a sign of non-determinism or non-hermeticity.

## Advanced Scheduling: Straggler Mitigation and Load Balancing

In large-scale parallel builds, especially with remote execution, the tail latency of a few slow actions can dominate total build time. These stragglers arise from heterogeneous hardware, noisy neighbors, garbage collection pauses, or simply actions with heavy I/O. A scheduler that only assigns work when workers become free may leave cores idle while waiting for a single slow task. To mitigate stragglers, build systems employ techniques borrowed from distributed computing: speculative execution, work stealing with victim selection, and dynamic rebalancing.

Speculative execution runs duplicate copies of a slow action on different workers, taking the first result. This wastes resources but reduces tail latency. The decision to speculate is based on a threshold: if an action has been running longer than expected (e.g., 1.5x the median duration for its type), the scheduler may launch a speculative copy. The expected duration can be learned from historical data or estimated from input size. Speculation is most effective when the cost of duplication is low relative to the cost of waiting.

Work stealing in a distributed setting requires a global view of load. A centralized scheduler can track queue lengths per worker and reassign tasks. Decentralized approaches use randomized stealing: an idle worker queries a few random peers and steals from the busiest. This scales better but may not find the most loaded worker. Hybrid approaches use a lightweight directory service to maintain approximate load information.

Resource-aware scheduling becomes more complex with remote execution. Workers may have different CPU counts, memory limits, or specialized accelerators. The scheduler must match actions to workers that satisfy their resource requirements. This is a multi-dimensional bin-packing problem. In practice, systems use labels and constraints: an action declares required labels (e.g., "gpu", "high-memory"), and the scheduler filters workers by labels. Priority is given to actions that are on the critical path and have scarce resource requirements.

Another challenge is locality: moving inputs and outputs across the network is expensive. A scheduler that ignores data locality can saturate the network. Some systems use a data-aware scheduler: it prefers workers that already have the input files cached, or that are in the same rack as the storage. This is analogous to data locality in MapReduce. Content-addressable storage (CAS) helps: if inputs are identified by hash, any worker with the hash can fetch them from a nearby cache. But the first fetch still costs bandwidth. Prefetching and replication of hot artifacts can reduce latency.

Fault tolerance is essential for long builds. Workers can crash, be preempted, or lose network connectivity. The scheduler must detect failures via heartbeats or timeouts and reschedule the action elsewhere. Idempotency is required: re-running an action should produce the same result. This is guaranteed by hermeticity and deterministic actions. If an action is non-deterministic, re-execution may produce different outputs, breaking the cache. Build systems often mark non-deterministic actions as non-cacheable or require them to be fixed.

## Caching Architectures: Local, Remote, and Distributed

Caching is the cornerstone of incremental builds. A well-designed cache can turn a full rebuild into a few seconds of metadata lookups. But cache design involves trade-offs in latency, storage cost, and consistency.

A local cache resides on the developer's machine. It is fast (no network) but limited in size and not shared across machines. Local caches are often implemented as a directory of output files keyed by action hash, or as a key-value store like RocksDB. Eviction is usually LRU or based on a size limit. Local caches are effective for repeated builds of the same target, but they miss when switching branches or cleaning the workspace.

A remote cache is shared across a team or organization. It stores action outputs in a central storage system, often a blob store like S3 or GCS, with a metadata index. Remote caches enable cache hits across machines, dramatically reducing build times for CI and developers. However, network latency can be significant. To mitigate this, systems use a tiered cache: check local first, then remote. Some systems also use a near cache or edge cache in the same data center to reduce latency.

The cache key is the critical design element. It must uniquely identify the action's inputs and environment. A typical key is a hash of:
- The action's command line (normalized to remove non-determinism like absolute paths).
- The hashes of all input files (content hashes, not timestamps).
- The hashes of the toolchain binaries and environment variables.
- A version identifier for the build system's caching semantics.

If any of these change, the key changes, and the cache misses. This ensures correctness but can lead to cache misses for trivial changes. For example, changing a comment in a header changes the header's hash, which changes the key for every compilation that includes it, even if the preprocessed output is identical. This is where early cutoff helps: the compilation action runs, produces an object file with the same hash as before, and the build system records that the output is unchanged. Dependents can then be skipped because their inputs (the object file) haven't changed. But the compilation itself still had to run. To avoid even that, some systems use content-based caching at a finer granularity, e.g., caching preprocessed output or using a preprocessor-aware hash. This is complex and toolchain-specific.

Distributed caches must handle consistency and eviction. If two workers produce different outputs for the same key, the cache must detect the conflict. This is usually a sign of non-determinism or non-hermeticity. The cache can either reject the new output, store both with a disambiguation, or mark the key as poisoned. Poisoning prevents further hits and alerts developers. Eviction policies in distributed caches often use a combination of LRU and cost: entries that are expensive to recompute (long build times) are kept longer. Some systems use a cache priority based on the action's critical path weight.

Cache poisoning and security are also concerns. A malicious actor could inject a poisoned cache entry that produces a backdoored binary. To prevent this, caches should be authenticated and access-controlled. Some systems sign cache entries or use a trusted build environment.

## Dynamic Dependency Discovery: Techniques and Trade-offs

We earlier touched on dynamic dependencies, but the engineering details are worth exploring. The most common case is C/C++ header dependencies. The compiler can output a list of headers it read using flags like `-MD` (GCC/Clang) or `/showIncludes` (MSVC). The build system captures this output and adds edges from each header to the compilation action. But when should this happen?

In a one-phase approach, the compilation runs, and the dependency list is parsed afterward. The action is considered complete, but its dependencies are only known after the fact. If a header was modified during the compilation, the action may have read a stale version. To handle this, the build system can check the modification times of discovered headers against the start time of the action. If any header was modified after the action started, the action is rerun. This is the approach used by Ninja with `depfile` and `restat`. It is simple and avoids a separate scanning phase, but it can cause reruns.

In a two-phase approach, a separate scanning step runs before compilation. For C/C++, this could be `gcc -M` or a faster preprocessor like `clang-scan-deps`. The scanner produces a dependency file without generating code. The build system then schedules the compilation only after all headers are known and up-to-date. This increases the total number of actions (scan + compile) but allows better scheduling: the compilation can start as soon as all headers are ready, and there is no risk of stale reads. However, scanning can be expensive, especially for large translation units. Some systems use a preprocessor cache to speed up scanning.

A third approach is runtime discovery with sandboxing: run the action in a sandbox that records every file read. The sandbox (e.g., using `ptrace`, `seccomp`, or a FUSE filesystem) intercepts file open calls and logs them. After the action completes, the build system knows exactly which files were read. This is precise but has high overhead. It is used by some research systems and by tools like `bazel`'s `sandboxfs` for specific cases.

The choice affects correctness and performance. One-phase is simple but may cause extra rebuilds. Two-phase is more predictable but doubles parsing. Runtime discovery is precise but slow. Many production systems use a hybrid: one-phase for most actions, with a fast scanner for languages that support it (e.g., Java, Go) and a fallback to one-phase for C/C++.

Cycle detection with dynamic dependencies is another challenge. Suppose a generated header `config.h` is produced by an action that depends on `main.c`, which includes `config.h`. This is a cycle. The build system must detect it. With static dependencies, a topological sort reveals cycles. With dynamic dependencies, the cycle may only become apparent after the action runs. Some systems allow a fixed-point iteration: run the action, see if it stabilizes (i.e., the output doesn't change), and if it does, rerun. If it doesn't stabilize after a few iterations, fail. This is rare and usually indicates a design flaw in the build.

## Hermeticity and Reproducibility: The Foundation of Correct Incremental Builds

Hermeticity means an action's output depends only on its declared inputs and the toolchain, not on the surrounding environment. This is a prerequisite for correct caching and remote execution. Without hermeticity, two runs of the same action on different machines can produce different outputs, leading to cache misses or, worse, cache hits with wrong outputs.

Achieving hermeticity requires controlling:
- Environment variables: Only a whitelist of variables should be visible. Variables like `PATH`, `HOME`, `TMPDIR` can affect tool behavior. Build systems set these explicitly.
- Filesystem: The action should not read files outside its declared inputs. Sandboxing (e.g., `bubblewrap`, `sandbox-exec`, Docker containers) restricts file access. On Linux, namespaces and `seccomp` can enforce this.
- Toolchain: The compiler, linker, and other tools must be pinned to exact versions. Their binaries are hashed and included in the cache key. Toolchains should be relocatable: they should not depend on absolute paths in the build environment.
- Time and randomness: Actions that read the current time or use random numbers are non-deterministic. Build systems may set `SOURCE_DATE_EPOCH` to a fixed timestamp to make builds reproducible.
- Network: Actions should not access the network. If they must download dependencies, those downloads should be modeled as separate actions with their own caching.

Reproducibility is the property that building the same source with the same toolchain yields bit-identical outputs. It is stronger than hermeticity because it also requires deterministic tool behavior. Many compilers are not fully deterministic (e.g., they may embed absolute paths or timestamps). Build systems can use flags like `-fdebug-prefix-map` to normalize paths, and `-ffile-prefix-map` for GCC. For full reproducibility, the entire toolchain must be audited.

The payoff of hermeticity and reproducibility is immense: remote caching works reliably, builds are faster, and debugging is easier. But the upfront cost is high. Developers must declare all dependencies explicitly, which can be tedious. Build systems mitigate this with automatic dependency discovery (as discussed) and by providing standard toolchain definitions.

## Build System Architectures: Monolithic vs. Modular, Centralized vs. Decentralized

The architecture of a build system determines its scalability, extensibility, and ease of maintenance. Early systems like Make were monolithic: a single binary that parsed makefiles and executed commands. Modern systems like Bazel are modular: a client communicates with a long-running server that maintains the build graph, cache, and scheduler. This separation allows the server to keep state across builds, enabling faster incremental builds.

Centralized architectures have a single scheduler that sees the entire graph. This simplifies critical-path scheduling and global resource management. However, it can become a bottleneck at high core counts or with many remote workers. Decentralized architectures distribute scheduling decisions across workers or a hierarchy of schedulers. For example, a two-level scheduler might have a central scheduler that assigns actions to pools, and each pool has a local scheduler that assigns to workers. This scales better but complicates global optimization.

The choice of architecture also affects fault tolerance. A centralized scheduler is a single point of failure. If it crashes, the build stops. Some systems replicate the scheduler or use a leader election protocol. Decentralized systems are more resilient but harder to debug.

In practice, most production build systems use a centralized scheduler with a distributed worker pool. The central scheduler is often a single process with a multi-threaded event loop, capable of handling tens of thousands of actions per second. It maintains the graph, computes critical paths, and dispatches actions. The workers are stateless and can be scaled horizontally. This design balances simplicity and scalability.

## Action Graph Optimization: Pruning, Fusing, and Sharing

Build graphs are often larger than necessary. A naive rule system can produce duplicate actions, redundant dependencies, and fine-grained nodes that impose scheduling overhead. Optimization passes reduce graph size and improve parallelism. One class is canonicalization: normalize command lines by sorting flags, removing absolute paths, and replacing temporary directories with placeholders. This increases action cache hits because logically identical actions map to the same key. Another is deduplication: if two actions have identical inputs, command lines, and toolchains, they can share a single execution. The scheduler runs one and copies outputs to all dependents. This is common for generated files that are included by many targets, such as protobuf headers or version stamps.

Pruning removes actions whose outputs are not needed for the requested targets. When a user builds a specific binary, the build system should not compile unrelated libraries. This requires backward reachability from requested outputs to sources. Some systems also perform forward pruning: if an action's output is unchanged after execution (early cutoff), its dependents are skipped. This dynamic pruning is more powerful than static pruning because it uses content hashes rather than declared dependencies. However, it requires that the action actually runs to discover that its output is unchanged. A hybrid approach uses a fast pre-check: if the input hashes are unchanged, skip the action entirely. If they changed, run the action and check the output hash.

Action fusion combines multiple small actions into one. For example, instead of compiling each source file separately and linking, some systems use unity builds that concatenate sources into a single translation unit. This reduces per-action overhead (process spawn, header parsing) but hurts incrementality: a change to one source rebuilds the entire unity file. Fusion is beneficial when actions are very short and the graph is dominated by scheduling overhead. The opposite is action splitting: breaking a large action into smaller ones to increase parallelism. For example, a monolithic link step can be split into partial links or thin archives. The trade-off is between parallelism and overhead.

Sharing is another optimization. Build systems can share intermediate artifacts across targets. For example, a static library used by multiple binaries should be built once. This is naturally handled by content-addressed caching: the library's action key is the same regardless of which binary depends on it. But sharing can also happen at a finer granularity. Some systems support partial compilation caches that store preprocessed output or object files keyed by header set. This is complex because it requires understanding the compiler's internal state. In practice, most systems rely on whole-action caching and early cutoff.

Graph optimization must preserve correctness. Removing an action is safe only if its outputs are not needed or can be recomputed from cached results. Fusing actions changes the granularity of incremental rebuilds, so it must be transparent to the user. Sharing requires that actions are deterministic and hermetic; otherwise, two targets might get different outputs. Build system authors must weigh these optimizations against complexity and debuggability.

## Toolchain Modeling and Platform Transitions

A build system is not just a scheduler; it is also a configuration manager. Modern builds target multiple platforms: Linux, macOS, Windows, Android, iOS, WebAssembly, and embedded systems. Each platform has its own compiler, linker, standard library, and system headers. The build system must model these differences without duplicating the entire graph for each platform.

The first step is to treat toolchains as first-class entities. A toolchain is a set of tools (compiler, assembler, linker, archiver) plus their configuration (flags, sysroot, target triple). Toolchains are identified by a hash of their contents and configuration. When an action runs, it uses a specific toolchain, and the toolchain's hash is part of the action's cache key. This ensures that switching toolchains invalidates the cache.

Platform transitions are edges in the graph that change the target platform. For example, a build might compile a code generator for the host platform, run it to produce source files, and then compile those sources for the target platform. The host and target toolchains are different, so the graph must distinguish them. A transition node takes an input configured for one platform and produces an output configured for another. This is sometimes called a configuration transition or split transition. Without transitions, the build system would need separate graphs for host and target, which complicates dependency tracking.

Transitions introduce complexity. They can create multiple configurations of the same target. For example, a library might be built for both host and target, with different flags. The build system must avoid name collisions in the output directory. It often uses a configuration hash in the output path, such as bazel-out/k8-fastbuild/bin/... This makes outputs self-describing but can lead to long paths and filesystem limits.

Toolchain resolution is the process of selecting a toolchain for a given platform and action. The build system maintains a registry of available toolchains, each with constraints (e.g., os: linux, cpu: x86_64). When an action needs a toolchain, the resolver matches constraints and picks the best fit. This allows the same build file to work on different machines without hardcoding paths. It also enables cross-compilation: the host machine may be x86_64 Linux, but the target is ARM Android. The resolver picks the Android toolchain for target actions and the host toolchain for host actions.

Hermetic toolchains are essential for remote execution. A toolchain should be self-contained: it should not depend on system-installed libraries or environment variables. Build systems often package toolchains as tarballs or OCI images that are unpacked into the sandbox. The toolchain's hash covers the entire package, so any change produces a new key. This is more robust than relying on system package managers, which can silently upgrade tools.

Platform transitions also interact with caching. If two configurations produce the same action key (because the toolchain hash is the same), they can share cache entries. But if the configurations differ only in non-semantic ways (e.g., a debug flag that doesn't affect output), the cache may miss unnecessarily. Some systems allow cache key normalization to strip such flags, but this is risky because it can hide real differences. A safer approach is to use feature flags that are explicitly declared as affecting or not affecting outputs. The build system can then include only affecting flags in the cache key.

## Sandboxing and Isolation Mechanisms

Sandboxing is the enforcement mechanism for hermeticity. It ensures that an action can only read its declared inputs and write its declared outputs. Without sandboxing, an action might accidentally read a file from the host system, creating a phantom dependency. It might also write outside its output directory, corrupting the build. Sandboxing is therefore critical for correctness, not just security.

On Linux, the primary tools are namespaces and seccomp. A typical sandbox uses mount namespaces to create a private filesystem view. The action's working directory is populated with symlinks or bind mounts to its inputs. The rest of the filesystem is either hidden or mounted read-only. User namespaces allow unprivileged sandboxing, where the action runs as a fake root inside the namespace but has no privileges outside. Seccomp filters restrict system calls, blocking network access, process creation, or other dangerous operations. Bubblewrap is a popular library that combines these features into a simple API.

Overlay filesystems are often used to provide a writable layer on top of a read-only base. The action writes to the overlay, and after completion, the build system extracts the outputs from the upper layer. This avoids modifying the original inputs and makes cleanup easy. However, overlayfs has performance overhead for many small files, which is common in builds. Some systems use a FUSE filesystem that intercepts file operations and logs them, providing both isolation and dependency discovery. FUSE is slower than kernel-level namespaces but more portable.

On macOS, sandbox-exec uses the Seatbelt policy engine to restrict file and network access. The policy is written in Scheme-like syntax and can be generated dynamically per action. macOS sandboxes are less flexible than Linux namespaces; for example, they cannot easily create a private mount namespace. Build systems often use a combination of sandbox-exec and a custom filesystem layout to achieve isolation. On Windows, job objects and restricted tokens provide process-level isolation, but filesystem virtualization is more limited. Some build systems use a virtual drive or a filter driver to redirect file paths.

Containers (Docker, OCI) are another sandboxing option. They provide a consistent environment across machines and are easy to distribute. However, they add startup latency (seconds) and require a container runtime. For short actions, this overhead can dominate. Some systems use lightweight containers or pre-warmed pools to reduce latency. Containers also make it harder to share the host's filesystem, so inputs must be copied or mounted. This is acceptable for remote execution but may be too slow for local builds.

Path mapping is a subtle issue. Actions often embed absolute paths in their outputs (e.g., debug info, __FILE__ macros). If the sandbox uses different paths than the original build, the outputs may not be reproducible. Build systems use flags like -fdebug-prefix-map to normalize paths. They also try to use the same working directory layout across local and remote execution. This is easier if the build system controls the entire filesystem view, which is why sandboxes often mount inputs at their canonical paths.

Output capture is the final step. After the action completes, the sandbox must identify which files were created or modified. Some systems declare outputs explicitly; others scan the sandbox for changes. Explicit outputs are faster and more reliable, but they require rule authors to list every output. Missing an output can cause silent failures. Scanning is more forgiving but can be slow for large directories. A hybrid approach uses a manifest: the action writes a list of outputs, and the sandbox verifies them.

## Observability and Build Event Protocols

A build system that cannot be observed is a black box. When a build is slow or incorrect, developers need to know why. Observability in build systems has evolved from simple console output to structured event streams. The Build Event Protocol (BEP) is a common design: the build system emits a stream of protocol buffers describing the start and end of actions, cache hits, test results, and errors. Consumers can subscribe to this stream and build dashboards, trace viewers, or CI integrations.

The most valuable observability data is per-action timing. By recording the start and end time of every action, the build system can compute the critical path and identify bottlenecks. A critical path visualization shows which actions determined the total build time. If a single action is on the critical path for 80% of the build, optimizing it yields the most benefit. Conversely, actions that run in parallel but take a long time may not affect the critical path if they have slack.

Cache hit rates are another key metric. A low hit rate means the build is doing redundant work. Causes include non-hermetic actions, changing environment variables, or cache eviction. By tracking hit/miss per action type, developers can find patterns. For example, if all C++ compilations miss because a generated header has a timestamp, the build system can be fixed to use a deterministic timestamp.

Remote execution adds network and worker metrics. The scheduler should report queue wait time, data transfer time, and execution time separately. This helps distinguish between slow actions and slow infrastructure. If queue wait is high, the scheduler needs more workers. If data transfer is high, the cache needs to be closer or the inputs need to be deduplicated. If execution is high, the action itself is slow.

Tracing is the next level. Build systems can emit OpenTelemetry spans for each action, including parent-child relationships. This allows the build to be viewed in standard tracing tools like Jaeger or Zipkin. Traces can be correlated with CI jobs, making it possible to see the entire pipeline from commit to artifact. Some systems also record resource usage (CPU, memory, I/O) per action, which helps with capacity planning.

Build scans are a commercial implementation of observability. They collect data from many builds and provide analytics: which targets are slowest, which actions are most cacheable, which dependencies are most fragile. They can also detect anti-patterns, such as actions that depend on the entire workspace or that use non-deterministic commands. The feedback loop from observability to build file authors is essential for maintaining a healthy build.

## Scaling Limits: Amdahl, Contention, and the Tail

Parallel builds do not scale linearly. Amdahl's law states that the speedup is limited by the serial fraction of the workload. In a build, the serial fraction includes parsing build files, computing the graph, scheduling, and any actions that are inherently sequential (e.g., linking a final binary). If 5% of the work is serial, the maximum speedup is 20x, regardless of core count. For large builds, the serial fraction is often in graph construction and scheduling, not in compilation.

Contention is the practical limit. As more workers access shared data structures, locks and atomic operations become bottlenecks. A centralized scheduler with a single mutex can only dispatch so many actions per second. Sharding the scheduler or using lock-free data structures can help. Memory bandwidth is another limit: compiling many files in parallel saturates the memory bus, reducing per-core performance. Filesystem metadata operations (stat, open, close) can also become a bottleneck, especially on network filesystems.

The tail is the most insidious. In a build with 10,000 actions, the total time is determined by the slowest action, not the average. If one action takes 10 minutes while the rest take seconds, the build takes 10 minutes. Stragglers can be caused by heterogeneous hardware, noisy neighbors, or actions that are inherently variable (e.g., linking large binaries). Mitigation strategies include speculative execution, dynamic rebalancing, and breaking large actions into smaller ones. But these add complexity and resource overhead.

Diminishing returns are inevitable. Adding more workers beyond a certain point increases contention and data transfer without reducing makespan. The optimal parallelism depends on the graph structure and action durations. Build systems should measure and tune. Some systems use feedback control: they monitor queue lengths and adjust the number of active workers to avoid oversubscription. Others use a fixed pool size based on the number of cores, which is simpler but may not be optimal for all workloads.

Workload characterization is a prerequisite for scaling. Developers should know the distribution of action durations, the average out-degree, the depth of the graph, and the cache hit rate. A build with many short actions benefits from low scheduling overhead and high parallelism. A build with a few long actions benefits from critical-path prioritization and straggler mitigation. There is no one-size-fits-all configuration.

Finally, scaling is not just about speed. It is also about reliability. A build that uses 1,000 workers will experience failures daily. The system must tolerate worker crashes, network partitions, and cache inconsistencies. This requires idempotent actions, retries with backoff, and a way to detect and quarantine bad workers. The engineering effort to scale a build system is as much about failure handling as it is about scheduling.

## Build Description Languages and Extensibility

A build system's user-facing language determines how easily developers can express dependencies, define new rules, and reason about correctness. Early systems like Make embedded a small imperative language with pattern rules and variables. Make's language is Turing-complete in practice, but its evaluation model is string-based and global. This makes it difficult to sandbox, cache, or parallelize analysis. Modern systems separate the description language from the execution engine. Ninja, for example, is intentionally not a general-purpose language; it is a low-level assembly for builds, generated by higher-level tools like CMake or Meson. Ninja's files are simple lists of rules and build edges, which allows its parser to be extremely fast and its execution to be predictable.

Bazel and Buck2 take a different approach: they expose a restricted, deterministic language (Starlark, a dialect of Python) for defining rules and macros. Starlark has no I/O, no network access, and no mutable global state. This restriction enables parallel evaluation of build files and caching of analysis results. A rule author defines a function that takes attributes and returns a set of providers—structured data describing outputs, runfiles, toolchains, and other metadata. The build system then constructs the action graph from these providers. This two-phase design—analysis then execution—is key to scalability. Analysis can be parallelized across packages, and its results can be cached and invalidated independently of action execution.

The trade-off is complexity. Rule authors must learn the provider model, the difference between configured targets and unconfigured targets, and the rules for hermeticity. Debugging build files is harder than debugging Makefiles because errors often surface during analysis rather than execution. However, the payoff is a build graph that is well-defined, queryable, and cacheable. Extensibility is also safer: a buggy rule cannot accidentally read the network or write outside its declared outputs if the sandbox is correctly configured.

Some systems choose a middle ground. Gradle uses a Kotlin or Groovy DSL that is Turing-complete but runs in a controlled JVM with dependency resolution and task graph construction. Gradle's configuration phase can be slow for large projects, which led to the configuration cache and isolated projects features. These features make the build configuration itself cacheable, so it does not need to rerun when nothing changed. This mirrors the analysis caching in Bazel but within a more general-purpose language.

The choice of language also affects tooling. A restricted language can be statically analyzed, auto-formatted, and indexed by IDEs. A general-purpose language requires more sophisticated tooling. For large monorepos, the ability to query the build graph—'which targets depend on this file?'—is essential. Query languages like Bazel's `query` and `cquery` operate on the post-analysis graph. They support set operations, dependency traversal, and filtering by rule kind. This turns the build system into a graph database for code, enabling impact analysis, ownership queries, and dead-code detection.

## External Dependencies and Repository Rules

Most builds depend on code outside the repository: libraries from package managers, prebuilt binaries, or generated code from external services. Managing these dependencies is a major source of non-hermeticity. If a build downloads a dependency at build time, the output depends on the network and on the current version of that dependency. This breaks caching and reproducibility. Modern build systems therefore treat external dependencies as first-class repository rules. A repository rule is a function that fetches or generates a set of files and makes them available as a workspace. The rule must be deterministic: given the same inputs, it must produce the same files. This usually means downloading by content hash and verifying the checksum.

Repository rules are typically executed during the loading phase, before analysis. Their outputs are cached in an external directory. If the rule's inputs (URL, hash, patches) change, the rule reruns. Some systems support lockfiles that pin the exact versions and hashes of all transitive dependencies. The lockfile is checked into version control, so a build is reproducible across machines. Without a lockfile, dependency resolution can drift, causing 'works on my machine' failures.

Dependency resolution itself is a hard problem. For ecosystems like Maven, npm, or Cargo, version constraints can conflict. Build systems either delegate resolution to the ecosystem's package manager or implement their own solver. Delegation is simpler but can introduce non-hermeticity if the package manager accesses the network or global caches. Implementing a solver gives more control but requires maintaining a SAT solver and a metadata database. In practice, many large monorepos avoid version solving entirely by vendoring all dependencies into the repository or by using a single version per library. This is the 'monorepo' approach: one version of every dependency, updated atomically across all projects. It eliminates diamond dependencies but requires coordination.

Security is another concern. External dependencies are a supply-chain risk. A build system should verify signatures or hashes, and it should record provenance. Some systems support SBOM (software bill of materials) generation from the build graph. Because the build graph knows every input and action, it can produce a detailed record of what went into an artifact. This is valuable for compliance and incident response.

## Remote Execution Protocols and Content-Addressable Storage

Remote execution turns a local build into a distributed system. The de facto standard is the Remote Execution API (REAPI), which defines a set of gRPC services: ContentAddressableStorage (CAS), ActionCache, Execution, and ByteStream. The CAS stores blobs by their cryptographic hash. An action is described by an Action message containing a Command (the command line, environment, working directory) and an input root (a Merkle tree of input file digests). The action's digest is the hash of the Action message. The ActionCache maps action digests to ActionResult messages, which list output file digests and exit codes. The Execution service accepts an action digest and a platform description, schedules the action on a worker, and streams updates.

This protocol enables interoperability: a client can use any compliant remote execution service, and a service can accept clients from different build systems. It also cleanly separates storage from execution. The CAS is a distributed, content-addressed blob store. Deduplication is automatic: identical files are stored once. This is a huge win for monorepos where many targets share generated headers or object files. However, the CAS must handle large blobs efficiently. A single binary can be gigabytes. Protocols use chunking and streaming to avoid loading entire blobs into memory. Content-defined chunking can improve deduplication across similar files, but it adds CPU overhead. Many systems use fixed-size chunks for simplicity.

The ActionCache is the remote equivalent of a local build cache. It is keyed by action digest, which includes the command, environment, and input tree. If the action has been executed before, the ActionResult is returned immediately. This is why hermeticity is critical: if the action depends on an undeclared environment variable, the digest will not capture it, and the cache may return a wrong result. To prevent this, remote execution services often run actions in a sandbox that hides the host environment. The client must explicitly declare all environment variables and input files.

Backpressure and flow control are important at scale. If thousands of clients request the same popular action, the Execution service must deduplicate in-flight requests. Some services implement a 'single-flight' mechanism: the first request executes the action, and subsequent requests wait for the result. This avoids redundant work. The CAS also needs garbage collection. Blobs that are no longer referenced by any ActionCache entry can be deleted. Reference counting or mark-and-sweep can be used. Because actions are immutable, garbage collection can be done safely as long as no client is currently using a blob. Leases or timeouts prevent premature deletion.

## Build Graph Querying and Impact Analysis

A build graph is not only for execution; it is also a database of code relationships. Querying this database enables impact analysis, which answers: given a set of changed files, which targets need to be rebuilt or tested? The naive answer is 'all transitive dependents.' But with early cutoff, a change may not actually affect the output of an action. A more precise analysis would need to run the build. However, even the naive answer is useful for CI: it narrows the set of tests to run. Build systems expose query commands that traverse the graph. For example, `bazel query 'rdeps(//..., //path/to:file)'` finds all targets that depend on a file. `rdeps` is reverse dependencies. This can be combined with filters: `kind('.*_test', rdeps(...))` finds all tests affected by a change.

Impact analysis is complicated by generated files and dynamic dependencies. If a change modifies a source file that generates a header, the header's dependents must be found. The query must traverse through actions, not just file dependencies. Some systems provide `aquery` (action query) to inspect the action graph. This is lower-level but more precise. It can show the exact command line and inputs for each action, which is useful for debugging cache misses.

For large monorepos, query performance matters. The graph can have millions of nodes and edges. In-memory traversal is fast, but loading the graph can take seconds. Some systems use lazy loading: only the parts of the graph needed for the query are loaded. Others maintain a persistent graph database that is updated incrementally. The query engine may also support caching of query results, so repeated queries are fast. This turns the build system into a service that developers and CI systems can query continuously.

Ownership and code review are other use cases. By mapping files to targets and targets to owners (via metadata), the build system can suggest reviewers for a change. It can also enforce dependency policies: for example, a library in a lower layer must not depend on a library in a higher layer. These policies are expressed as queries and checked in CI. This prevents architectural erosion in large codebases.

## Test Scheduling and Sharding

Tests are actions that produce a result (pass/fail) rather than a file. They are often the longest part of a CI pipeline. Build systems that treat tests as first-class actions can cache test results: if the test binary and its inputs are unchanged, the test is skipped. This is a massive time saver. The cache key includes the test binary's hash, the test's environment, and any data files. If a test is flaky, caching a passing result can hide a real failure. Some systems allow tests to be marked as non-cacheable, or they cache only failures for analysis.

Sharding splits a test suite into multiple shards that run in parallel. The build system must know how to shard: by test case, by file, or by a custom sharding function. The sharding function must be deterministic so that results can be combined. Some test frameworks support sharding natively (e.g., JUnit, pytest). The build system schedules each shard as a separate action, possibly on different workers. The results are aggregated. Sharding improves parallelism but adds overhead for small test suites. A threshold is often used: only shard if the suite has more than N tests.

Test scheduling also interacts with resource constraints. Tests may need exclusive access to a database, a port, or a GPU. The build system models these as resources. A test that needs a database acquires a semaphore before running. This prevents port conflicts and resource exhaustion. Some systems provide a test runner that manages these resources dynamically, creating and tearing down databases per test. This is common in cloud CI.

Flaky tests are a major problem. A build system can retry failed tests automatically, but this wastes resources and can mask real bugs. A better approach is to quarantine flaky tests: run them but do not block the build. The build system tracks flakiness statistics and alerts owners. Some systems use a 'test impact analysis' to run only tests affected by a change, reducing the chance of hitting a flaky test unrelated to the change.

## Incremental Linking and Whole-Program Optimization

Linking is often the serial bottleneck in a build. The linker reads all object files, resolves symbols, and produces a binary. For large programs, this can take minutes. Incremental linking aims to reduce this by reusing previous link state. The linker can produce a 'thin' archive or a partial link that is later combined. Some linkers support incremental linking natively (e.g., Microsoft's LINK, LLVM's lld with `--incremental`). The build system must model the link action and its inputs. If only one object file changes, the linker can patch the existing binary instead of relinking from scratch. This requires the linker to maintain a side file with symbol and relocation information.

Whole-program optimization (LTO) conflicts with incremental linking. LTO requires the entire program's intermediate representation to optimize across modules. This means the linker must see all object files, which breaks incrementality. ThinLTO solves this by splitting the program into modules and performing summary-based optimization. Each module is compiled to a summary, and the linker uses summaries to decide which modules to import for inlining. The build system can cache ThinLTO summaries and backend compilations. A change to one module only recompiles that module and its importers, not the whole program. This is a significant engineering achievement, but it requires tight integration between the compiler, linker, and build system.

Distributed ThinLTO further parallelizes the backend: the linker produces a set of backend tasks, each optimizing a module. These tasks are sent to remote workers. The build system schedules them like any other action. The final link combines the optimized objects. This turns a serial link into a parallel build step. The trade-off is increased complexity and data movement: the linker must ship intermediate representations to workers.

## Build System Performance Engineering

Performance engineering of build systems is a discipline in itself. The first step is measurement. Build systems should emit detailed timing data: time spent parsing build files, analyzing targets, scheduling actions, executing actions, and transferring data. A trace of a build can be visualized as a timeline or flame graph. The critical path is the most important metric: it tells you the minimum possible build time given infinite parallelism. If the critical path is much shorter than the actual build time, the bottleneck is resource contention or scheduling inefficiency. If the critical path is close to the actual time, the bottleneck is a serial chain of actions.

Profiling the build system itself is also necessary. The scheduler may spend too much time in graph traversal or lock contention. The cache may be slow due to disk I/O or network latency. The sandbox may add overhead per action. Tools like `perf`, `strace`, and `bpftrace` can reveal syscall bottlenecks. Memory usage matters for large graphs: interning strings and using compact data structures can reduce cache misses. Persistent data structures allow sharing graph snapshots across builds, avoiding re-parsing.

Tuning parameters include the number of workers, the size of the action cache, the sandbox type, and the network timeout. These interact. For example, increasing workers may improve throughput but increase contention on the CAS. A local SSD cache may be faster than a remote cache for small actions, but a remote cache is better for sharing across machines. Some systems use a hybrid: local cache for hot actions, remote cache for cold actions. The eviction policy should keep actions that are expensive to recompute.

Benchmarking is essential. A build system should have a suite of representative graphs: a large C++ project, a Java monorepo, a Go microservice, a mobile app. Synthetic benchmarks can stress specific aspects: deep dependency chains, wide fan-out, many small actions, few large actions. Regression testing should run on every commit to catch performance regressions. A 10% slowdown in scheduling can add minutes to a large build.

Finally, performance is not just about speed. It is also about predictability. A build that takes 10 minutes every time is easier to plan around than one that takes 2 minutes or 20 minutes depending on cache state. Reducing variance is as valuable as reducing mean time. This means stable cache hit rates, consistent worker performance, and graceful degradation under load.
