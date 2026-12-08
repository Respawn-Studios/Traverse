import ExplorerCore
import Foundation

public struct TARBreadcrumb: Sendable { public let folder:TARFolderID;public let name:String }
public struct TARDirectoryPage: Sendable {
    public let folder:TARFolderID,breadcrumbs:[TARBreadcrumb],items:[TARArchiveItem]
    public let offset:Int,total:Int
    public var hasNext:Bool{offset+items.count<total}
}
public struct TARNameSearchPage: Sendable {
    public let items:[TARArchiveItem];public let offset:Int,total:Int
    public var hasNext:Bool{offset+items.count<total}
}
public struct TARItemLocation: Sendable { public let folder:TARFolderID;public let offset:Int }
/// Three different sizes from one completed explicit preparation. The decoded
/// size includes TAR headers and padding; the member total does not.
public struct TARCompressedPreparationSummary: Sendable {
    public let compressedBytes: UInt64
    public let decodedTARBytes: UInt64
    public let memberLogicalBytes: UInt64
}
/// Opaque exact catalog/source choices, never destination or access authority.
public struct TARExtractionSelection: Sendable,CustomStringConvertible,CustomDebugStringConvertible {
    internal struct Root: Sendable {let path:String;let kind:TARMemberKind}
    internal let binding:TARSourceBinding,roots:[Root],wholeArchive:Bool
    public var count:Int{roots.count}
    /// The sealed source archive, never a filesystem URL for a member.
    public var archiveURL: URL { binding.source }
    public var isWholeArchive:Bool{wholeArchive}
    public var displayNames:[String]{roots.map(\.path)}
    public var singleFileName: String? { singleName(kind: .file) }
    public var singleFolderName: String? { singleName(kind: .directory) }
    private func singleName(kind: TARMemberKind) -> String? {
        guard !wholeArchive, roots.count == 1, let root = roots.first, root.kind == kind else { return nil }
        return root.path.split(separator: "/").last.map(String.init)
    }
    public var description:String{wholeArchive ? "whole archive selection":"\(count) archive selections"}
    public var debugDescription:String{description}
}
public actor TARArchiveSession {
    public nonisolated let root:TARFolderID
    public nonisolated let summary:TARArchiveSummary
    public nonisolated let isCompressed: Bool
    public nonisolated let compressedPreparation: TARCompressedPreparationSummary?
    private var storage:TARCatalogStorage?
    private var binding:TARSourceBinding?
    private let allowsXZOriginalUpdate: Bool
    private struct Query: Equatable {let folder:Int?;let text:String;let symbols:Bool;let order:TARArchiveOrder}
    private var cached:(Query,[Int])?
    internal init(_ storage:TARCatalogStorage,binding:TARSourceBinding?=nil, allowsXZOriginalUpdate: Bool = false){
        root = .init(owner:UUID(),node:0);summary=storage.summary;isCompressed=binding?.compressed != nil
        self.allowsXZOriginalUpdate = allowsXZOriginalUpdate
        if let compressed = binding?.compressed {
            compressedPreparation = .init(compressedBytes: UInt64(compressed.original.stamp.size),
                                          decodedTARBytes: compressed.decodedBytes,
                                          memberLogicalBytes: storage.summary.logicalBytes)
        } else { compressedPreparation = nil }
        self.storage=storage;self.binding=binding
    }
    /// Cache freshness only. A prepared compressed catalog remains bound to
    /// its original compressed source; this never reads or decodes its body.
    public func matchesCurrentSourceObservation() async -> Bool {
        guard storage != nil, let binding,
              await PinnedLocalFileSource.isCurrentObservation(at: binding.source, observed: binding.stamp),
              storage != nil, !Task.isCancelled else { return false }
        do { try binding.compressed?.validate(); return true } catch { return false }
    }
    internal func contentCheckBinding() throws -> TARSourceBinding {
        guard storage != nil, let binding else { throw TARArchiveFailure.closed }
        return binding
    }
    /// Resolve a value-only navigation address in this exact immutable catalog.
    /// It is never a filesystem path or a persisted session capability.
    public func folder(at components:[String])throws->TARFolderID {
        guard let storage else{throw TARArchiveFailure.closed}
        do{try ArchiveLocation.validateFolderPath(components)}catch{throw TARArchiveFailure.invalidSelection}
        guard components.count<=63,components.allSatisfy({$0.utf8.count<=255}) else{throw TARArchiveFailure.limited}
        var cursor=0
        for component in components {
            try Task.checkCancellation()
            guard let next=try storage.nodes[cursor].children.first(where:{index in
                try Task.checkCancellation()
                return storage.nodes[index].name.utf8.elementsEqual(component.utf8)
            }),storage.nodes[next].kind == .directory else{throw TARArchiveFailure.invalidSelection}
            cursor=next
        }
        try Task.checkCancellation()
        return .init(owner:root.owner,node:cursor)
    }
    public func folderPath(of folder:TARFolderID)throws->[String] {
        guard let storage else{throw TARArchiveFailure.closed}
        guard folder.owner==root.owner,storage.nodes.indices.contains(folder.node),
              storage.nodes[folder.node].kind == .directory else{throw TARArchiveFailure.invalidSelection}
        try Task.checkCancellation()
        var components=[String](),cursor=folder.node
        while cursor != 0 {
            try Task.checkCancellation()
            guard components.count<63,let parent=storage.nodes[cursor].parent else{throw TARArchiveFailure.invalidSelection}
            components.append(storage.nodes[cursor].name);cursor=parent
        }
        try Task.checkCancellation();return Array(components.reversed())
    }
    public func page(in folder:TARFolderID,offset:Int=0,filter:String="",symbolTolerant:Bool=true,sorting order:TARArchiveOrder = .init())throws->TARDirectoryPage{
        guard let storage else{throw TARArchiveFailure.closed}
        guard folder.owner==root.owner,storage.nodes.indices.contains(folder.node),storage.nodes[folder.node].kind == .directory else{throw TARArchiveFailure.invalidSelection}
        let ids=try matches(.init(folder:folder.node,text:filter,symbols:symbolTolerant,order:order),storage:storage)
        let rows=try pageItems(ids,offset:offset,nodes:storage.nodes)
        var crumbs=[TARBreadcrumb](),cursor:Int?=folder.node
        while let index=cursor{crumbs.append(.init(folder:.init(owner:root.owner,node:index),name:storage.nodes[index].name));cursor=storage.nodes[index].parent}
        return .init(folder:folder,breadcrumbs:crumbs.reversed(),items:rows,offset:min(offset,ids.count),total:ids.count)
    }
    public func searchNames(_ query:String,offset:Int=0,symbolTolerant:Bool=true,sorting order:TARArchiveOrder = .init())throws->TARNameSearchPage{
        guard let storage else{throw TARArchiveFailure.closed}
        let ids=try matches(.init(folder:nil,text:query,symbols:symbolTolerant,order:order),storage:storage)
        return .init(items:try pageItems(ids,offset:offset,nodes:storage.nodes),offset:min(offset,ids.count),total:ids.count)
    }
    public func location(of id:TARItemID,sorting order:TARArchiveOrder = .init())throws->TARItemLocation{
        guard let storage else{throw TARArchiveFailure.closed};try require(id,nodes:storage.nodes)
        guard let parent=storage.nodes[id.node].parent else{throw TARArchiveFailure.invalidSelection}
        let ids=try TARCatalogOrdering.ids(storage.nodes[parent].children,nodes:storage.nodes,order:order,check:{try Task.checkCancellation()})
        guard let offset=ids.firstIndex(of:id.node)else{throw TARArchiveFailure.invalidSelection}
        return .init(folder:.init(owner:root.owner,node:parent),offset:(offset/256)*256)
    }
    public func selectionForExtraction(_ ids:Set<TARItemID>)throws->TARExtractionSelection{
        guard let storage else{throw TARArchiveFailure.closed}
        guard let binding,!ids.isEmpty,ids.count<=1024 else{throw TARArchiveFailure.invalidSelection}
        var selected=Set<Int>()
        for id in ids{
            try Task.checkCancellation();try require(id,nodes:storage.nodes)
            guard [.file,.directory].contains(storage.nodes[id.node].kind)else{throw TARArchiveFailure.unsupported}
            selected.insert(id.node)
        }
        var roots=[TARExtractionSelection.Root]()
        for index in selected.sorted(){
            var parent=storage.nodes[index].parent,covered=false
            while let value=parent,value != 0{if selected.contains(value){covered=true;break};parent=storage.nodes[value].parent}
            if !covered{roots.append(.init(path:path(index,nodes:storage.nodes),kind:storage.nodes[index].kind))}
        }
        return .init(binding:binding,roots:roots,wholeArchive:false)
    }
    public func selectionForMemberChanges(_ ids: Set<TARItemID>) throws -> TARMemberSelection {
        guard (1...128).contains(ids.count) else { throw TARArchiveFailure.invalidSelection }
        let selected = try selectionForExtraction(ids)
        guard allowsXZOriginalUpdate || !selected.binding.usesXZ else { throw TARArchiveFailure.unsupported }
        return .init(binding: selected.binding, roots: selected.roots,
            coveredSelectionCount: ids.count - selected.roots.count)
    }

    public func selectionForSingleFileXZCopy(_ id: TARItemID) throws -> TARMemberSelection {
        let selected = try selectionForExtraction([id])
        guard selected.binding.usesXZ, selected.roots.count == 1, selected.roots.first?.kind == .file else {
            throw TARArchiveFailure.unsupported
        }
        return .init(binding: selected.binding, roots: selected.roots, coveredSelectionCount: 0)
    }

    /// Immutable selected roots for a native export offer. A selected folder
    /// absorbs selected descendants. This captures catalog metadata and a
    /// prepared-copy lease only; no destination or body-production authority.
    public func rootsForExport(_ ids: Set<TARItemID>) throws -> [TARExtractionSelection] {
        guard (1...128).contains(ids.count) else { throw TARArchiveFailure.invalidSelection }
        let selection = try selectionForExtraction(ids)
        return selection.roots.map {
            TARExtractionSelection(binding: selection.binding, roots: [$0], wholeArchive: false)
        }
    }
    public func destinationForMemberChanges(_ folder: TARFolderID) throws -> TARMemberDestination {
        guard let binding, allowsXZOriginalUpdate || !binding.usesXZ else { throw TARArchiveFailure.unsupported }
        let path = try folderPath(of: folder)
        return .init(binding: binding, virtualFolder: path.joined(separator: "/"))
    }
    public func destinationForAddingFileToXZCopy(_ folder: TARFolderID) throws -> TARMemberDestination {
        guard let binding, binding.usesXZ else { throw TARArchiveFailure.unsupported }
        let path = try folderPath(of: folder)
        return .init(binding: binding, virtualFolder: path.joined(separator: "/"), copyAddsOneRegularFile: true)
    }
    public func selectionForWholeExtraction()throws->TARExtractionSelection{
        guard storage != nil else{throw TARArchiveFailure.closed}
        guard let binding else{throw TARArchiveFailure.invalidSelection}
        return .init(binding:binding,roots:[],wholeArchive:true)
    }
    /// Explicit, complete regular-member preview; this operation reads no body.
    public func selectionForTextPreview(_ id:TARItemID)throws->TARTextPreviewSelection {
        try selectionForPreview(id, limits: .init(), image: false)
    }
    internal func selectionForTextPreview(atPath path: String) throws -> TARTextPreviewSelection {
        guard let storage else { throw TARArchiveFailure.closed }
        var cursor = 0
        for component in path.split(separator: "/") {
            try Task.checkCancellation()
            guard let next = storage.nodes[cursor].children.first(where: {
                storage.nodes[$0].name.utf8.elementsEqual(component.utf8)
            }) else { throw TARArchiveFailure.changed }
            cursor = next
        }
        return try selectionForPreview(.init(owner: root.owner, node: cursor), limits: .init(), image: false)
    }
    public func selectionForImagePreview(_ id: TARItemID) throws -> TARTextPreviewSelection {
        try selectionForPreview(id, limits: .image, image: true)
    }
    public func selectionForQuickLook(_ id: TARItemID) throws -> TARTextPreviewSelection {
        try selectionForPreview(id, limits: .quickLook, image: false)
    }
    private func selectionForPreview(_ id: TARItemID, limits: TARTextPreviewLimits, image: Bool) throws -> TARTextPreviewSelection {
        guard let storage else{throw TARArchiveFailure.closed}
        try Task.checkCancellation();try require(id,nodes:storage.nodes)
        guard let binding,storage.nodes[id.node].kind == .file,
              let record=storage.nodes[id.node].record,record.kind == .file,
              !image || ArchiveImagePreview.supportsFilename(storage.nodes[id.node].name),
              record.path.utf8.elementsEqual(path(id.node,nodes:storage.nodes).utf8) else{
            throw TARTextPreviewFailure.unsupported
        }
        guard record.bytes<=limits.maximumBytes else{throw TARTextPreviewFailure.tooLarge}
        return .init(binding:binding,record:record)
    }
    public func close(){storage=nil;binding=nil;cached=nil}
    private func matches(_ query:Query,storage:TARCatalogStorage)throws->[Int]{
        guard query.text.utf8.count<=128 else{throw TARArchiveFailure.limited}
        try Task.checkCancellation();if let cached,cached.0==query{return cached.1}
        let candidates=query.folder.map{storage.nodes[$0].children} ?? Array(storage.nodes.indices.dropFirst())
        let key=FilenameMatching.folded(query.text,symbolTolerant:query.symbols)
        var filtered=[Int]();filtered.reserveCapacity(candidates.count)
        for index in candidates{
            try Task.checkCancellation()
            if key.isEmpty || (query.symbols ? storage.nodes[index].symbols:storage.nodes[index].literal).contains(key){filtered.append(index)}
        }
        let ids=try TARCatalogOrdering.ids(filtered,nodes:storage.nodes,order:query.order,check:{try Task.checkCancellation()});cached=(query,ids);return ids
    }
    private func require(_ id:TARItemID,nodes:[TARCatalogNode])throws{
        guard id.owner==root.owner,id.node>0,nodes.indices.contains(id.node)else{throw TARArchiveFailure.invalidSelection}
    }
    private func pageItems(_ ids:[Int],offset:Int,nodes:[TARCatalogNode])throws->[TARArchiveItem]{
        guard offset>=0 else{throw TARArchiveFailure.limited};try Task.checkCancellation()
        let start=min(offset,ids.count),end=min(start+256,ids.count)
        return try ids[start..<end].map{index in
            try Task.checkCancellation();let node=nodes[index]
            return .init(id:.init(owner:root.owner,node:index),name:node.name,path:path(index,nodes:nodes),kind:node.kind,logicalBytes:node.logical,modification:node.record?.modification,
                linkTarget:node.record?.linkTarget,folder:node.kind == .directory ? .init(owner:root.owner,node:index):nil)
        }
    }
    private func path(_ index:Int,nodes:[TARCatalogNode])->String{
        var names=[String](),cursor=index
        while cursor != 0{names.append(nodes[cursor].name);guard let parent=nodes[cursor].parent else{break};cursor=parent}
        return names.reversed().joined(separator:"/")
    }
}
