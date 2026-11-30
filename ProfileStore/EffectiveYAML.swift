import CYaml
import Foundation
import Yams

enum EffectiveYAML {
    static func compose(data: Data) throws -> Node {
        var hasMerge = false
        return try compose(data: data, hasMerge: &hasMerge)
    }

    static func compose(data: Data, hasMerge: inout Bool, maximumNodes: Int = 262_144,
                        maximumScalarBytes: Int = YAMLDocument.maximumBytes) throws -> Node {
        guard data.count <= YAMLDocument.maximumBytes else { throw ProfileStoreError.tooLarge }
        guard let yaml = String(data: data, encoding: .utf8) else { throw ProfileStoreError.invalidUTF8 }
        let budget = YAMLExpansionBudget(maximumNodes: maximumNodes, maximumScalarBytes: maximumScalarBytes)
        try budget.check(data)
        do {
            let preserving = Constructor(Constructor.defaultScalarMap.mapValues { _ in { Node.scalar($0) } })
            guard let document = try Yams.compose(yaml: yaml, .default, preserving, .utf8), document.mapping != nil else {
                throw ProfileStoreError.invalidYAML
            }
            hasMerge = false
            let mergeTag = Tag(.merge)
            var hasComplexKey = false
            func inspect(_ node: Node) {
                if let mapping = node.mapping {
                    for (key, value) in mapping {
                        hasMerge = hasMerge || key.tag == mergeTag
                        hasComplexKey = hasComplexKey || key.scalar == nil
                        inspect(key)
                        inspect(value)
                    }
                } else if let sequence = node.sequence {
                    for child in sequence { inspect(child) }
                }
            }
            inspect(document)
            guard hasMerge else { return document }
            guard !hasComplexKey, let represented = document.any as? NodeRepresentable else { throw ProfileStoreError.invalidYAML }
            return try represented.represented()
        } catch let error as ProfileStoreError { throw error }
        catch { throw ProfileStoreError.invalidYAML }
    }
}

// Check libyaml's event stream before Yams composes nodes or hashes complex mapping keys.
// Each completed anchor records its expanded size, so an alias costs one lookup.
private struct YAMLExpansionBudget {
    let maximumNodes: Int
    let maximumScalarBytes: Int

    private struct Size {
        var nodes = 1
        var bytes = 0
        var height = 0
    }

    func check(_ data: Data) throws {
        guard !data.isEmpty else { throw ProfileStoreError.invalidYAML }
        var parser = yaml_parser_t()
        guard yaml_parser_initialize(&parser) != 0 else { throw ProfileStoreError.invalidYAML }
        defer { yaml_parser_delete(&parser) }
        var nodesLeft = maximumNodes
        var bytesLeft = maximumScalarBytes
        var anchors = [String: Size]()

        func charge(_ size: Size, at depth: Int) throws {
            guard depth + size.height <= 64, size.nodes <= nodesLeft, size.bytes <= bytesLeft else {
                throw ProfileStoreError.tooLarge
            }
            nodesLeft -= size.nodes
            bytesLeft -= size.bytes
        }

        func nextNode(at depth: Int) throws -> Size? {
            var event = yaml_event_t()
            guard yaml_parser_parse(&parser, &event) != 0 else { throw ProfileStoreError.invalidYAML }
            defer { yaml_event_delete(&event) }
            var size = Size()
            let anchor: UnsafeMutablePointer<UInt8>?
            switch event.type {
            case YAML_STREAM_START_EVENT, YAML_DOCUMENT_START_EVENT:
                return try nextNode(at: depth)
            case YAML_SEQUENCE_END_EVENT, YAML_MAPPING_END_EVENT, YAML_STREAM_END_EVENT:
                return nil
            case YAML_ALIAS_EVENT:
                guard let saved = anchors[String(cString: event.data.alias.anchor)] else {
                    throw ProfileStoreError.invalidYAML
                }
                try charge(saved, at: depth)
                return saved
            case YAML_SCALAR_EVENT:
                let scalar = event.data.scalar
                size.bytes = scalar.length
                try charge(size, at: depth)
                anchor = scalar.anchor
            case YAML_SEQUENCE_START_EVENT, YAML_MAPPING_START_EVENT:
                try charge(size, at: depth)
                while let child = try nextNode(at: depth + 1) {
                    size.nodes += child.nodes
                    size.bytes += child.bytes
                    size.height = max(size.height, 1 + child.height)
                }
                anchor = event.type == YAML_SEQUENCE_START_EVENT ? event.data.sequence_start.anchor : event.data.mapping_start.anchor
            default:
                throw ProfileStoreError.invalidYAML
            }
            if let anchor { anchors[String(cString: anchor)] = size }
            return size
        }

        try data.withUnsafeBytes { buffer in
            yaml_parser_set_encoding(&parser, YAML_UTF8_ENCODING)
            yaml_parser_set_input_string(&parser, buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count)
            _ = try nextNode(at: 0)
        }
    }
}
