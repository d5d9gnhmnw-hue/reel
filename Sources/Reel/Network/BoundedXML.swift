import Foundation

/// The one XML reader for everything that comes from the network (RSS, XSPF, ASX, UPnP device descriptions, SOAP and
/// DIDL-Lite): it builds a small tree and refuses documents past fixed limits. External entities and DTDs are never
/// loaded (Foundation's parser is told not to resolve them, and the document is cut off if it declares a DOCTYPE with
/// entity definitions). Nothing here touches the network or the disk.
final class XMLNode {
    let name: String
    var attributes: [String: String] = [:]
    var text = ""
    var children: [XMLNode] = []
    weak var parent: XMLNode?
    /// On the root: how many `Limits.repeatedElement` were read over.
    var leftOut = 0

    init(name: String) { self.name = name }

    /// The element name without a namespace prefix, lowercased ("itunes:Duration" -> "duration").
    var local: String { (name.split(separator: ":").last.map(String.init) ?? name).lowercased() }

    func child(_ localName: String) -> XMLNode? { children.first { $0.local == localName } }
    func all(_ localName: String) -> [XMLNode] { children.filter { $0.local == localName } }
    func attribute(_ key: String) -> String? { attributes.first { $0.key.lowercased() == key.lowercased() }?.value }
    var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Every descendant (depth first), at most `limit`.
    func descendants(limit: Int = 50_000) -> [XMLNode] {
        var out: [XMLNode] = []
        var stack = [self]
        while let node = stack.popLast(), out.count < limit {
            for child in node.children.reversed() { stack.append(child) }
            if node !== self { out.append(node) }
        }
        return out
    }
}

enum BoundedXML {
    struct Limits {
        var maxBytes = 1_048_576
        var maxDepth = 24
        var maxNodes = 20_000
        var maxTextPerNode = 262_144
        var maxAttributesPerNode = 32
        /// Elements of this name past the first `maxRepeated` are read over, with all they hold: they are not built and do not count.
        var repeatedElement: String? = nil
        var maxRepeated = 0
    }

    enum Failure: Error, Equatable { case tooLarge, tooDeep, tooManyNodes, hasEntityDeclarations, notXML }

    /// Parses `data` into a tree, or throws. Never loads anything outside `data`.
    static func parse(_ data: Data, limits: Limits = Limits()) throws -> XMLNode {
        guard data.count <= limits.maxBytes else { throw Failure.tooLarge }
        // A DOCTYPE with its own ENTITY definitions is how entity-expansion and external-entity attacks are written. No feed needs one.
        if declaresEntities(data) { throw Failure.hasEntityDeclarations }
        let builder = Builder(limits: limits)
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.delegate = builder
        builder.parser = parser
        let ok = parser.parse()
        if let failure = builder.failure { throw failure }
        guard ok || builder.root?.children.isEmpty == false, let root = builder.root else { throw Failure.notXML }
        root.leftOut = max(0, builder.repeated - limits.maxRepeated)
        return root
    }

    /// Whether the document declares an entity anywhere (not only in its first bytes: a long comment in front pushed the declaration out of sight), in
    /// UTF-8 or in UTF-16/UTF-32 (found by the zero bytes or the byte-order mark), which a byte search for the ASCII text would never match.
    static func declaresEntities(_ data: Data) -> Bool {
        func has(_ text: String) -> Bool { text.range(of: "<!ENTITY", options: [.caseInsensitive, .literal]) != nil }
        if has(String(decoding: data, as: UTF8.self)) { return true }
        let head = data.prefix(64)
        let wide = head.starts(with: [0xFF, 0xFE]) || head.starts(with: [0xFE, 0xFF]) || head.starts(with: [0x00, 0x00, 0xFE, 0xFF]) || head.contains(0)
        guard wide else { return false }
        for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian, .utf32LittleEndian, .utf32BigEndian] {
            if let text = String(data: data, encoding: encoding), has(text) { return true }
        }
        return false
    }

    private final class Builder: NSObject, XMLParserDelegate {
        let limits: Limits
        var root: XMLNode?
        var current: XMLNode?
        var depth = 0
        var count = 0
        var failure: Failure?
        weak var parser: XMLParser?
        var repeated = 0
        var skipping = 0

        init(limits: Limits) { self.limits = limits }

        func fail(_ f: Failure) { failure = f; parser?.abortParsing() }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            depth += 1
            if depth > limits.maxDepth { fail(.tooDeep); return }
            if skipping > 0 { skipping += 1; return }
            if let wanted = limits.repeatedElement, (elementName.split(separator: ":").last.map(String.init) ?? elementName).lowercased() == wanted {
                repeated += 1
                if repeated > limits.maxRepeated { skipping = 1; return }
            }
            count += 1
            if count > limits.maxNodes { fail(.tooManyNodes); return }
            let node = XMLNode(name: elementName)
            for (k, v) in attributeDict.prefix(limits.maxAttributesPerNode) { node.attributes[k] = String(v.prefix(8192)) }
            node.parent = current
            current?.children.append(node)
            if root == nil { root = node }
            current = node
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard skipping == 0, let current, current.text.utf8.count + string.utf8.count <= limits.maxTextPerNode else { return }
            current.text += string
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            guard skipping == 0, let current, current.text.utf8.count + CDATABlock.count <= limits.maxTextPerNode else { return }
            current.text += String(decoding: CDATABlock, as: UTF8.self)
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            depth -= 1
            if skipping > 0 { skipping -= 1; return }
            current = current?.parent
        }
    }
}
