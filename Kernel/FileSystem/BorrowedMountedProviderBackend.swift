/// A platform-neutral `VFSFileServiceBackend` over one mounted provider.
///
/// Both pointers are borrowed for the complete lifetime of this value. They
/// must address stable, initialized storage and must not be deinitialized or
/// moved while a backend copy exists. Copies alias the same namespace and
/// provider; they never copy a block transport, DMA queue, filesystem cache, or
/// provider state. The owner serializes all namespace/provider access and must
/// revoke process handles before unmounting or replacing either object.
struct BorrowedMountedProviderBackend<Provider: VFSNodeProvider>:
    VFSFileServiceBackend {
    private let namespace: UnsafeMutablePointer<VFSMountNamespace>
    private let provider: UnsafeMutablePointer<Provider>
    private let boundMountIdentifier: VFSMountIdentifier
    private let boundMountGeneration: UInt64
    private let boundVolumeIdentifier: VFSVolumeIdentifier
    private let providerRoot: VFSNodeIdentifier

    init?(
        borrowing namespace: UnsafeMutablePointer<VFSMountNamespace>?,
        provider: UnsafeMutablePointer<Provider>?,
        mountIdentifier: VFSMountIdentifier,
        rootNode: VFSNodeIdentifier
    ) {
        guard let namespace,
              let provider,
              Self.isAligned(namespace),
              Self.isAligned(provider),
              rootNode.volume == provider.pointee.volumeIdentifier,
              let mountBinding = namespace.pointee.binding(for: mountIdentifier),
              mountBinding.mount.volume.identifier == rootNode.volume,
              mountBinding.mount.volume.visibility == .namespace
        else { return nil }
        self.namespace = namespace
        self.provider = provider
        boundMountIdentifier = mountIdentifier
        boundMountGeneration = mountBinding.generation
        boundVolumeIdentifier = rootNode.volume
        providerRoot = rootNode
    }

    mutating func resolve(
        path: VFSCanonicalPath
    ) -> FileServicePathResolutionResult {
        guard providerIdentityIsStable else {
            return .failure(.unavailable)
        }
        switch namespace.pointee.resolve(path) {
        case .syntheticDirectory:
            return .syntheticDirectory
        case .unmounted:
            return .notMounted
        case .mount(let resolution):
            guard resolution.mount.mountIdentifier == boundMountIdentifier else {
                // A registry may chain one such backend per provider. This
                // instance must never send another mount to its provider.
                return .notMounted
            }
            guard resolution.mount.volume.identifier == boundVolumeIdentifier,
                  resolution.mount.volume.visibility == .namespace
            else { return .failure(.corrupt) }
            guard mountBindingIsStable else {
                return .failure(.unavailable)
            }
            return resolve(
                relativePath: resolution.relativePath,
                mount: resolution.mount
            )
        }
    }

    mutating func metadata(
        for handle: VFSOpenHandle
    ) -> VFSMetadataResult {
        guard let failure = handleFailure(handle) else {
            switch provider.pointee.metadata(for: handle.node) {
            case .metadata(let metadata):
                guard metadata.identifier == handle.node else {
                    return .failure(.corrupt)
                }
                return .metadata(metadata)
            case .failure(let failure):
                return .failure(failure)
            }
        }
        return .failure(failure)
    }

    mutating func resolveParent(
        path: VFSCanonicalPath
    ) -> FileServiceParentResolutionResult {
        guard providerIdentityIsStable else {
            return .failure(.unavailable)
        }
        switch namespace.pointee.resolve(path) {
        case .syntheticDirectory:
            return .syntheticDirectory
        case .unmounted:
            return .notMounted
        case .mount(let resolution):
            guard resolution.mount.mountIdentifier == boundMountIdentifier else {
                return .notMounted
            }
            guard resolution.mount.volume.identifier == boundVolumeIdentifier,
                  resolution.mount.volume.visibility == .namespace
            else { return .failure(.corrupt) }
            guard mountBindingIsStable else {
                return .failure(.unavailable)
            }
            let relative = resolution.relativePath
            guard !relative.isMountRoot else { return .immutableRoot }
            guard relative.componentCount > 0,
                  let name = relative.component(
                      at: relative.componentCount - 1
                  )
            else { return .failure(.corrupt) }
            switch resolve(
                relativePath: relative,
                mount: resolution.mount,
                componentLimit: relative.componentCount - 1
            ) {
            case .node(let mount, let metadata):
                guard metadata.kind == .directory else {
                    return .failure(.notDirectory)
                }
                return .parent(mount: mount, metadata: metadata, name: name)
            case .denied(let denial):
                return .denied(denial)
            case .syntheticDirectory:
                return .syntheticDirectory
            case .notMounted:
                return .notMounted
            case .failure(let failure):
                return .failure(failure)
            }
        }
    }

    mutating func createNode(
        in parent: VFSOpenHandle,
        name: VFSNameView,
        kind: VFSNodeKind,
        timestamp: VFSTimestamp
    ) -> VFSNodeCreationResult {
        if let failure = handleFailure(parent) {
            return .failure(.provider(failure))
        }
        guard parent.access.contains(.create.union(.traverse)),
              kind == .regularFile || kind == .directory
        else { return .failure(.provider(.unavailable)) }
        switch provider.pointee.createNode(
            parent: parent.node,
            name: name,
            kind: kind,
            timestamp: timestamp
        ) {
        case .created(let metadata):
            guard metadata.identifier.volume == boundVolumeIdentifier,
                  metadata.kind == kind
            else { return .failure(.provider(.corrupt)) }
            return .created(metadata)
        case .failure(let failure):
            return .failure(failure)
        }
    }

    mutating func removeNode(
        from parent: VFSOpenHandle,
        name: VFSNameView,
        timestamp: VFSTimestamp
    ) -> FileServiceNodeRemovalResult {
        if let failure = handleFailure(parent) {
            return .failure(.provider(failure))
        }
        guard parent.access.contains(.remove.union(.traverse)) else {
            return .failure(.provider(.unavailable))
        }
        let removed: VFSNodeIdentifier
        switch provider.pointee.lookup(parent: parent.node, name: name) {
        case .node(let metadata):
            guard metadata.identifier.volume == boundVolumeIdentifier else {
                return .failure(.provider(.corrupt))
            }
            removed = metadata.identifier
        case .failure(let failure):
            return .failure(.provider(failure))
        }
        switch provider.pointee.removeNode(
            parent: parent.node,
            name: name,
            timestamp: timestamp
        ) {
        case .completed:
            return .removed(removed)
        case .failure(let failure):
            return .failure(failure)
        }
    }

    mutating func renameNode(
        from sourceParent: VFSOpenHandle,
        sourceName: VFSNameView,
        to destinationParent: VFSOpenHandle,
        destinationName: VFSNameView,
        timestamp: VFSTimestamp
    ) -> VFSNodeMutationResult {
        if let failure = handleFailure(sourceParent) {
            return .failure(.provider(failure))
        }
        if let failure = handleFailure(destinationParent) {
            return .failure(.provider(failure))
        }
        guard sourceParent.mountIdentifier == destinationParent.mountIdentifier,
              sourceParent.access.contains(.remove.union(.traverse)),
              destinationParent.access.contains(.create.union(.traverse))
        else { return .failure(.provider(.unavailable)) }
        return provider.pointee.renameNode(
            sourceParent: sourceParent.node,
            sourceName: sourceName,
            destinationParent: destinationParent.node,
            destinationName: destinationName,
            timestamp: timestamp
        )
    }

    mutating func read(
        from handle: VFSOpenHandle,
        at offset: UInt64,
        into output: UnsafeMutableRawBufferPointer
    ) -> VFSDataIOResult {
        guard let failure = handleFailure(handle) else {
            return provider.pointee.read(
                node: handle.node,
                at: offset,
                into: output
            )
        }
        return .failure(failure)
    }

    mutating func write(
        to handle: VFSOpenHandle,
        at offset: UInt64,
        from input: UnsafeRawBufferPointer
    ) -> VFSDataIOResult {
        guard let failure = handleFailure(handle) else {
            return provider.pointee.write(
                node: handle.node,
                at: offset,
                from: input
            )
        }
        return .failure(failure)
    }

    mutating func write(
        to handle: VFSOpenHandle,
        at offset: UInt64,
        from input: UnsafeRawBufferPointer,
        modifiedAtIfChanged timestamp: VFSTimestamp
    ) -> VFSDataIOResult {
        guard let failure = handleFailure(handle) else {
            return provider.pointee.write(
                node: handle.node,
                at: offset,
                from: input,
                modifiedAtIfChanged: timestamp
            )
        }
        return .failure(failure)
    }

    mutating func readDirectory(
        from handle: VFSOpenHandle,
        after cookie: VFSDirectoryCookie,
        nameOutput: UnsafeMutableRawBufferPointer
    ) -> VFSDirectoryReadResult {
        guard let failure = handleFailure(handle) else {
            switch provider.pointee.readDirectory(
                node: handle.node,
                after: cookie,
                nameOutput: nameOutput
            ) {
            case .entry(let entry, let nextCookie):
                guard entry.identifier.volume == boundVolumeIdentifier else {
                    return .failure(.corrupt)
                }
                return .entry(entry, nextCookie: nextCookie)
            case .end:
                return .end
            case .staleCookie:
                return .staleCookie
            case .nameBufferTooSmall(let requiredByteCount):
                return .nameBufferTooSmall(
                    requiredByteCount: requiredByteCount
                )
            case .failure(let failure):
                return .failure(failure)
            }
        }
        return .failure(failure)
    }

    private mutating func resolve(
        relativePath: VFSRelativePathView,
        mount: VFSMountDescriptor,
        componentLimit: Int? = nil
    ) -> FileServicePathResolutionResult {
        guard relativePath.componentCount >= 0,
              relativePath.componentCount
                <= VFSPathLimits.maximumComponentCount
        else { return .failure(.corrupt) }
        if relativePath.isMountRoot {
            guard relativePath.componentCount == 0 else {
                return .failure(.corrupt)
            }
        } else if relativePath.componentCount == 0 {
            return .failure(.corrupt)
        }
        let traversedComponentCount = componentLimit
            ?? relativePath.componentCount
        guard traversedComponentCount >= 0,
              traversedComponentCount <= relativePath.componentCount
        else { return .failure(.corrupt) }

        let rootMetadata: VFSNodeMetadata
        switch provider.pointee.metadata(for: providerRoot) {
        case .metadata(let metadata):
            guard metadata.identifier == providerRoot,
                  metadata.kind == .directory
            else { return .failure(.corrupt) }
            rootMetadata = metadata
        case .failure(let failure):
            return .failure(failure)
        }
        if traversedComponentCount == 0 {
            return .node(mount: mount, metadata: rootMetadata)
        }
        guard mount.userAccess.contains(.traverse) else {
            return .denied(.deniedByMount)
        }

        var current = rootMetadata
        var components = relativePath.makeComponentIterator()
        var componentIndex = 0
        while componentIndex < traversedComponentCount {
            guard current.kind == .directory else {
                return .failure(.notDirectory)
            }
            guard current.availableAccess.contains(.traverse) else {
                return .denied(.deniedByNode)
            }
            guard let component = components.next() else {
                return .failure(.corrupt)
            }
            switch provider.pointee.lookup(
                parent: current.identifier,
                name: component
            ) {
            case .node(let metadata):
                guard metadata.identifier.volume == boundVolumeIdentifier else {
                    return .failure(.corrupt)
                }
                current = metadata
            case .failure(let failure):
                return .failure(failure)
            }
            componentIndex += 1
        }
        return .node(mount: mount, metadata: current)
    }

    private var providerIdentityIsStable: Bool {
        provider.pointee.volumeIdentifier == boundVolumeIdentifier
            && providerRoot.volume == boundVolumeIdentifier
    }

    private func handleFailure(
        _ handle: VFSOpenHandle
    ) -> VFSProviderFailure? {
        guard providerIdentityIsStable else { return .unavailable }
        guard handle.mountIdentifier == boundMountIdentifier else {
            return .unavailable
        }
        guard handle.node.volume == boundVolumeIdentifier else {
            return .corrupt
        }
        guard mountBindingIsStable else {
            return .unavailable
        }
        return nil
    }

    private var mountBindingIsStable: Bool {
        guard let binding = namespace.pointee.binding(
            for: boundMountIdentifier
        ) else { return false }
        return binding.generation == boundMountGeneration
            && binding.mount.volume.identifier == boundVolumeIdentifier
            && binding.mount.volume.visibility == .namespace
    }

    private static func isAligned<T>(_ pointer: UnsafeMutablePointer<T>) -> Bool {
        UInt(bitPattern: pointer) & UInt(MemoryLayout<T>.alignment - 1) == 0
    }
}

extension SwiftFSPersistentProvider {
    mutating func createNode(
        parent: VFSNodeIdentifier,
        name: VFSNameView,
        kind: VFSNodeKind,
        timestamp: VFSTimestamp
    ) -> VFSNodeCreationResult {
        switch create(
            parent: parent,
            name: name,
            kind: kind,
            timestamp: timestamp
        ) {
        case .created(let metadata):
            return .created(metadata)
        case .failure(let failure):
            return .failure(Self.projectedMutationFailure(failure))
        }
    }

    mutating func removeNode(
        parent: VFSNodeIdentifier,
        name: VFSNameView,
        timestamp: VFSTimestamp
    ) -> VFSNodeMutationResult {
        projectMutationResult(
            remove(parent: parent, name: name, timestamp: timestamp)
        )
    }

    mutating func renameNode(
        sourceParent: VFSNodeIdentifier,
        sourceName: VFSNameView,
        destinationParent: VFSNodeIdentifier,
        destinationName: VFSNameView,
        timestamp: VFSTimestamp
    ) -> VFSNodeMutationResult {
        projectMutationResult(
            rename(
                sourceParent: sourceParent,
                sourceName: sourceName,
                destinationParent: destinationParent,
                destinationName: destinationName,
                timestamp: timestamp
            )
        )
    }

    private func projectMutationResult(
        _ result: SwiftFSMutationResult
    ) -> VFSNodeMutationResult {
        switch result {
        case .completed:
            return .completed
        case .failure(let failure):
            return .failure(Self.projectedMutationFailure(failure))
        }
    }

    private static func projectedMutationFailure(
        _ failure: SwiftFSMutationFailure
    ) -> VFSNodeMutationFailure {
        switch failure {
        case .provider(let providerFailure):
            return .provider(providerFailure)
        case .rootImmutable:
            return .rootImmutable
        case .directoryNotEmpty:
            return .directoryNotEmpty
        case .wouldCreateCycle:
            return .wouldCreateCycle
        }
    }
}
