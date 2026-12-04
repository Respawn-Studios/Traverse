import Foundation

/// Parameter help for direct calls to recognizable declarations in an open
/// buffer. The candidates are source declarations, not type resolution.
struct EditorCallParameterQuery: Sendable {
    static func supports(_ language: TextSyntaxLanguage) -> Bool {
        [.swift, .python, .ruby, .kotlin, .go, .rust, .zig, .java, .csharp, .dart, .javascript, .typescript, .php, .r, .julia, .lua, .elixir, .wgsl, .fortran, .powershell, .cmake].contains(language)
            || isCFamily(language)
    }

    static func supportsArgumentTemplates(_ language: TextSyntaxLanguage) -> Bool {
        [.swift, .python, .ruby, .kotlin, .go, .rust, .zig, .java, .csharp, .dart, .javascript, .typescript, .php, .r, .julia, .lua, .fortran, .powershell, .cmake].contains(language)
            || isCFamily(language)
    }

    private static func isCFamily(_ language: TextSyntaxLanguage) -> Bool {
        language != .java && language != .csharp && EditorCFamilyOutline.languages.contains(language)
    }

    struct Candidate: Sendable {
        let signature: String
        let parameter: String?
        let entry: EditorDocumentOutline.Entry
        let argumentTemplate: EditorArgumentTemplate?
    }

    struct Result: Sendable {
        let name: String
        let argument: Int?
        let candidates: [Candidate]
        let hasMore: Bool
        let emptyArguments: NSRange?
    }

    let text: String
    let tokens: [TextSyntaxToken]
    let outline: EditorDocumentOutline
    let language: TextSyntaxLanguage
    let caret: Int

    private struct MemberScope {
        let owner: Int
        let caller: Int?
    }

    private struct Group {
        let opening: Int
        let closing: UInt16
        var separators: [Int] = []
        var uncertain = false
        var topLevel = false
        var hasSpread = false
        var insidePHPAttribute = false
        var juliaKeywordStart: Int?
        var defaultedParameters: Set<Int> = []
        var memberScope: MemberScope?
        var topLevelCaller: Int?
        var typeArgumentDepth = 0

        var argument: Int? { uncertain ? nil : separators.count + 1 }

        func segments(in source: NSString, through end: Int) -> [String] {
            let starts = [opening + 1] + separators.map { $0 + 1 }
            return zip(starts, separators + [end]).map { start, stop in
                source.substring(with: .init(location: start, length: stop - start)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        func parameters(in source: NSString, through end: Int) -> [String]? {
            guard !uncertain, typeArgumentDepth == 0 else { return nil }
            let text = segments(in: source, through: end)
            if text == [""] { return [] }
            let parts = text.last == "" ? Array(text.dropLast()) : text
            return parts.contains("") ? nil : parts
        }
    }

    func matches(includeArgumentTemplates: Bool = false, cancelled: @escaping @Sendable () -> Bool) -> Result? {
        let source = text as NSString
        guard Self.supports(language), (0...source.length).contains(caret), source.length <= 131_072,
              outline.availability == .ready else { return nil }
        if language == .elixir {
            return includeArgumentTemplates ? nil : EditorElixirSyntax.callParameters(self, in: source, cancelled: cancelled)
        }
        if language == .fortran {
            guard !tokens.contains(where: { $0.kind == .comment && NSLocationInRange(caret, $0.range) }) else { return nil }
            return EditorFortranSyntax.callParameters(in: text, at: caret,
                includeArgumentTemplate: includeArgumentTemplates, cancelled: cancelled)
        }
        if language == .powershell {
            return EditorPowerShellSyntax.callParameters(self, in: source, preparingInsertion: includeArgumentTemplates, cancelled: cancelled)
        }
        if language == .cmake {
            return EditorCMakeSyntax.callParameters(self, in: source, preparingInsertion: includeArgumentTemplates, cancelled: cancelled)
        }
        let php = language == .php
        let swift = language == .swift
        let python = language == .python
        let ruby = language == .ruby
        let r = language == .r
        let julia = language == .julia
        let lua = language == .lua
        let wgsl = language == .wgsl
        if wgsl, tokens.contains(where: { $0.kind == .comment && NSLocationInRange(caret, $0.range) }) { return nil }
        let rOrJuliaTemplate = (r || julia) && includeArgumentTemplates
        let java = language == .java
        let cSharp = language == .csharp
        let scopedMembers = java || cSharp
        let dart = language == .dart
        let zig = language == .zig
        let kotlin = language == .kotlin
        let kotlinTemplate = kotlin && includeArgumentTemplates
        let tracksMemberScopes = scopedMembers || kotlin
        let cFamily = Self.isCFamily(language)
        let cFamilyTemplate = cFamily && includeArgumentTemplates
        let checksTopLevelFunctionScope = dart || kotlinTemplate || cFamilyTemplate
        if php, !allowsPHPCall(in: source, cancelled: cancelled) { return nil }
        let declarations = outline.entries.filter {
            $0.kind == .function && $0.parametersOffset != nil && (!php || $0.depth == 0)
        }
        let script = language == .javascript || language == .typescript
        let scriptClasses: [Int: (scope: EditorDocumentOutline.Scope, name: NSRange)] = script ? outline.scopes.reduce(into: [:]) { result, scope in
            if let opening = scope.openingOffset, let name = EditorJavaScriptStructure.plainClassName(scope, in: source) {
                result[opening] = (scope, name)
            }
        } : [:]
        guard !declarations.isEmpty || !scriptClasses.isEmpty else { return nil }
        let codeTokens: [TextSyntaxToken]
        if script {
            guard let opaque = EditorJavaScriptStructure.opaqueTokens(in: text, cancelled: cancelled) else { return nil }
            codeTokens = opaque
        } else { codeTokens = tokens }
        let rComments = r ? Dictionary(uniqueKeysWithValues: codeTokens.lazy.filter { $0.kind == .comment }
            .map { (NSMaxRange($0.range), $0.range.location) }) : [:]

        func directName(before offset: Int, forCall: Bool) -> String? {
            if script { return EditorJavaScriptStructure.directName(before: offset, in: source, ignoring: codeTokens, forCall: forCall) }
            if r { return EditorRSyntax.directCallName(before: offset, in: source, commentsEndingAt: rComments) }
            if julia { return EditorJuliaSyntax.directCallName(before: offset, in: source) }
            return self.name(before: offset, in: source)
        }
        var declarationOffsets = Set(declarations.compactMap(\.parametersOffset))
        var constructorOffsets = Set<Int>()
        var constructors: [Int: [EditorDocumentOutline.Entry]] = [:]
        let scriptLines = scriptClasses.isEmpty ? nil : EditorLineIndex(text)
        var signatures: [Int: (group: Group, end: Int)] = [:]
        var closedFunctionBodies: Set<Int> = []
        var checkedArgumentEnds: [Int: Int] = [:]
        var pythonFileCalls: Set<Int> = []
        var swiftFileCalls: Set<Int> = []
        var zigFileBraces: Set<Int> = []
        var zigMemberParents: [Int: Int] = [:]
        var stack: [Group] = []
        var call: Group?, closedCall: (group: Group, end: Int)?, observedCaret = false
        var hasScriptDecorator = false
        let memberTypes = tracksMemberScopes ? outline.scopes.reduce(into: [Int: EditorDocumentOutline.Scope]()) { result, scope in
            if scope.entry.kind == .type, let opening = scope.openingOffset { result[opening] = scope }
        } : [:]
        let memberMethods = tracksMemberScopes ? outline.scopes.reduce(into: [Int: EditorDocumentOutline.Scope]()) { result, scope in
            if scope.entry.kind == .function, let opening = scope.openingOffset { result[opening] = scope }
        } : [:]
        let topLevelFunctionBodies: [Int: Int] = checksTopLevelFunctionScope ? outline.scopes.reduce(into: [:]) { result, scope in
            if scope.entry.kind == .function, scope.entry.depth == 0,
               let opening = scope.openingOffset, let parameters = scope.entry.parametersOffset {
                result[opening] = parameters
            }
        } : [:]
        var memberDeclarations: [Int: Int] = [:]
        func memberScope(for opener: Int) -> MemberScope? {
            var enclosing = stack.filter { $0.closing == 125 }.map(\.opening)
            var caller: Int?
            if !declarationOffsets.contains(opener) {
                guard let method = enclosing.popLast(), memberMethods[method] != nil else { return nil }
                caller = method
            }
            // An unknown brace can introduce a different member or local scope.
            guard let owner = enclosing.last, let type = memberTypes[owner], enclosing.allSatisfy({ memberTypes[$0] != nil }),
                  !cSharp || !EditorCSharpOutline.hasNamespaceIntroducer(at: type.entry.offset, in: source) else { return nil }
            return .init(owner: owner, caller: caller)
        }
        let result = EditorDelimiterWalk.codeUnits(in: source, tokens: codeTokens, language: language, cancelled: cancelled) { offset, unit in
            if !observedCaret, offset >= caret {
                observedCaret = true
                call = stack.last { $0.closing == 41 }
            }
            switch unit {
            case 40, 91, 123:
                guard stack.count < 256 else { return .depthLimit }
                let topLevel = stack.isEmpty
                if unit == 40, stack.count == 1, let owner = stack.last?.opening, let type = scriptClasses[owner],
                   let keyword = EditorJavaScriptStructure.constructorMember(before: offset, within: owner, in: source,
                       ignoring: codeTokens, typed: language == .typescript),
                   let position = scriptLines?.location(at: keyword) {
                    declarationOffsets.insert(offset)
                    constructorOffsets.insert(offset)
                    constructors[owner, default: []].append(.init(title: type.scope.entry.title, line: position.line,
                        offset: keyword, depth: 0, kind: .function, parametersOffset: offset))
                }
                if zig, unit == 123, topLevel { zigFileBraces.insert(offset) }
                if zig, unit == 40, declarationOffsets.contains(offset), stack.count == 1,
                   let parent = stack.last, parent.closing == 125 {
                    zigMemberParents[offset] = parent.opening
                }
                let insidePHPAttribute = php && (stack.last?.insidePHPAttribute == true
                    || unit == 91 && offset > 0 && source.character(at: offset - 1) == 35)
                let member = tracksMemberScopes && unit == 40 ? memberScope(for: offset) : nil
                if let member, declarationOffsets.contains(offset) { memberDeclarations[offset] = member.owner }
                var topLevelCaller: Int?
                if checksTopLevelFunctionScope, unit == 40 {
                    let braces = stack.filter { $0.closing == 125 }
                    if braces.count == 1, let brace = braces.first { topLevelCaller = topLevelFunctionBodies[brace.opening] }
                }
                stack.append(.init(opening: offset, closing: unit == 40 ? 41 : unit == 91 ? 93 : 125,
                                   topLevel: topLevel, insidePHPAttribute: insidePHPAttribute, memberScope: member, topLevelCaller: topLevelCaller))
            case 41, 93, 125:
                guard let group = stack.popLast(), group.closing == unit else {
                    stack.removeAll(keepingCapacity: true)
                    return nil
                }
                if script || r || julia || kotlinTemplate || cFamilyTemplate, group.opening == call?.opening { closedCall = (group, offset) }
                if script || php, includeArgumentTemplates, group.topLevel, group.closing == 125 {
                    closedFunctionBodies.insert(group.opening)
                }
                if script, group.closing == 125, stack.count == 1, let owner = stack.last?.opening, scriptClasses[owner] != nil {
                    closedFunctionBodies.insert(group.opening)
                }
                if python || lua || wgsl || cSharp || zig || dart && includeArgumentTemplates || rOrJuliaTemplate || cFamilyTemplate || !scriptClasses.isEmpty,
                   group.closing == 41, checkedArgumentEnds.count < 4_096 {
                    checkedArgumentEnds[group.opening] = offset
                    if python, group.topLevel { pythonFileCalls.insert(group.opening) }
                }
                if swift, group.closing == 41, group.topLevel, swiftFileCalls.count < 4_096 { swiftFileCalls.insert(group.opening) }
                if declarationOffsets.contains(group.opening), offset - group.opening <= 512,
                   !(cFamily || script || php) || group.topLevel || constructorOffsets.contains(group.opening) {
                    signatures[group.opening] = (group, offset)
                }
            case 46 where script || php:
                if offset + 2 < source.length, source.character(at: offset + 1) == 46, source.character(at: offset + 2) == 46,
                   let index = stack.indices.last, stack[index].closing == 41 { stack[index].hasSpread = true }
            case 64 where script:
                hasScriptDecorator = true
            case 59 where julia:
                if let index = stack.indices.last, stack[index].closing == 41 {
                    if stack[index].juliaKeywordStart == nil, stack[index].separators.count < 32 {
                        stack[index].separators.append(offset)
                        stack[index].juliaKeywordStart = stack[index].separators.count
                    } else { stack[index].uncertain = true }
                }
            case 61 where (python || php) && includeArgumentTemplates:
                if let index = stack.indices.last, stack[index].closing == 41, declarationOffsets.contains(stack[index].opening),
                   offset + 1 < source.length, source.character(at: offset + 1) != 61,
                   offset > 0, ![33, 58, 61].contains(source.character(at: offset - 1)) {
                    let parameter = stack[index].separators.count
                    stack[index].defaultedParameters.insert(parameter)
                }
            case 61 where script && includeArgumentTemplates || kotlin || cSharp || julia && includeArgumentTemplates || cFamilyTemplate:
                if let index = stack.indices.last, stack[index].closing == 41, declarationOffsets.contains(stack[index].opening),
                   stack[index].typeArgumentDepth == 0,
                   offset + 1 < source.length, ![61, 62].contains(source.character(at: offset + 1)),
                   offset > 0, ![33, 60, 61, 62].contains(source.character(at: offset - 1)) {
                    stack[index].defaultedParameters.insert(stack[index].separators.count)
                }
            case 60 where php || ruby || r || julia || dart, 62 where php || ruby || r || julia || dart:
                break
            case 62 where kotlin && offset > 0 && source.character(at: offset - 1) == 45:
                break
            case 60 where scopedMembers || kotlin || wgsl, 62 where scopedMembers || kotlin || wgsl:
                guard let index = stack.indices.last, stack[index].closing == 41 else { return nil }
                let depth = stack[index].typeArgumentDepth + (unit == 60 ? 1 : -1)
                if declarationOffsets.contains(stack[index].opening), (0...8).contains(depth),
                   !(kotlin || cSharp) || !stack[index].defaultedParameters.contains(stack[index].separators.count) {
                    stack[index].typeArgumentDepth = depth
                } else { stack[index].uncertain = true }
            case 62 where script && offset > 0 && source.character(at: offset - 1) == 61:
                break
            case 44, 60, 62, 124:
                guard unit != 124 || language == .rust,
                      let index = stack.indices.last, stack[index].closing == 41 else { return nil }
                if stack[index].typeArgumentDepth > 0 { return nil }
                if unit == 44, stack[index].separators.count < 32 { stack[index].separators.append(offset) }
                else { stack[index].uncertain = true }
            default: break
            }
            return nil
        }
        guard case .complete = result, !cancelled() else { return nil }
        if !observedCaret { call = stack.last { $0.closing == 41 } }
        guard let call, !call.insidePHPAttribute, !declarationOffsets.contains(call.opening) else { return nil }
        if wgsl {
            let caller = outline.scope(containing: .init(location: call.opening, length: 0))
            guard caller?.entry.kind == .function, let body = caller?.openingOffset, body < call.opening else { return nil }
        }
        let name: String
        let pythonMember: (receiver: EditorDocumentOutline.PythonReceiver?, lines: EditorLineIndex)?
        let scoped: [EditorDocumentOutline.Entry]?
        var pythonConstructor = false
        var swiftConstructor = false
        var scriptConstructor = false
        var pythonQualifiedMethod = false
        var dartInstanceScope: Range<Int>?
        var kotlinReceiverScope: Range<Int>?
        var zigNamespace: EditorDocumentOutline.Scope? = nil
        if cSharp, let range = cSharpConstructedName(before: call.opening, in: source) {
            let spelling = source.substring(with: range)
            let types = memberTypes.values
            let matching = types.filter { $0.entry.title.utf16.elementsEqual(spelling.utf16) }
            let namespaces = types.filter { EditorCSharpOutline.hasNamespaceIntroducer(at: $0.entry.offset, in: source) }
            func namespace(at position: Int) -> Set<Int> {
                Set(namespaces.filter { $0.entry.offset < position && position < $0.end }.map(\.entry.offset))
            }
            guard source.range(of: #"(?m)^[ \t]*#[ \t]*(if|elif|else|endif)\b"#, options: .regularExpression).location == NSNotFound,
                  matching.count == 1, let type = matching.first, let owner = type.openingOffset,
                  let typeName = EditorCSharpOutline.plainConstructorTypeName(type, in: source),
                  namespace(at: type.entry.offset) == namespace(at: range.location),
                  !types.contains(where: {
                      $0.entry.offset < type.entry.offset && type.entry.offset < $0.end
                          && !EditorCSharpOutline.hasNamespaceIntroducer(at: $0.entry.offset, in: source)
                  }) else { return nil }
            let constructors = declarations.filter {
                $0.title.utf16.elementsEqual(spelling.utf16) && $0.parametersOffset.flatMap { memberDeclarations[$0] } == owner
                    && !EditorCSharpOutline.isStaticMember(at: $0.offset, in: source)
            }
            let completedConstructions = checkedArgumentEnds.filter {
                cSharpConstructedName(before: $0.key, in: source).map { source.substring(with: $0) == spelling } == true
            }
            guard constructors.count == 1, let constructor = constructors.first,
                  EditorCSharpOutline.isPublicInstanceConstructor(constructor, in: source),
                  !hasConflictingCallBinding(spelling, in: source, within: 0..<source.length,
                    keeping: [typeName.location, constructor.offset, range.location],
                    argumentEnds: completedConstructions, cancelled: cancelled) else { return nil }
            name = spelling
            pythonMember = nil
            scoped = [constructor]
        } else if scopedMembers {
            guard let member = call.memberScope, let direct = memberCallName(before: call.opening, in: source) else { return nil }
            name = direct.name
            pythonMember = nil
            var callerIsStatic = false
            if cSharp {
                guard let opener = member.caller, let caller = memberMethods[opener] else { return nil }
                callerIsStatic = EditorCSharpOutline.isStaticMember(at: caller.entry.offset, in: source)
                if direct.explicit, callerIsStatic { return nil }
                if !direct.explicit {
                    let keep = [caller.entry.offset, direct.offset]
                    guard !hasConflictingCallBinding(name, in: source, within: caller.entry.offset..<caller.end,
                        keeping: Set(keep), argumentEnds: checkedArgumentEnds, cancelled: cancelled) else { return nil }
                }
            }
            scoped = declarations.filter { entry in
                guard entry.title.utf16.elementsEqual(name.utf16), memberTypes[member.owner]?.entry.title != entry.title,
                      entry.parametersOffset.flatMap({ memberDeclarations[$0] }) == member.owner else { return false }
                guard cSharp else { return true }
                let targetIsStatic = EditorCSharpOutline.isStaticMember(at: entry.offset, in: source)
                return (!callerIsStatic || targetIsStatic) && (!direct.explicit || !targetIsStatic)
            }
        } else if zig {
            guard let member = identifierRange(before: call.opening, in: source),
                  let preceding = previousCodeEnd(before: member.location, in: source) else { return nil }
            name = source.substring(with: member)
            pythonMember = nil
            if preceding > 0, source.character(at: preceding - 1) == 46 {
                guard let owner = checkedZigNamespace(before: preceding - 1, in: source, fileBraces: zigFileBraces,
                    argumentEnds: checkedArgumentEnds, cancelled: cancelled), let body = owner.openingOffset else { return nil }
                zigNamespace = owner
                scoped = declarations.filter { entry in
                    entry.title.utf16.elementsEqual(name.utf16) && entry.bodyOpening != nil
                        && entry.parametersOffset.flatMap { zigMemberParents[$0] } == body
                }
            } else {
                guard directName(before: call.opening, forCall: true) == name,
                      preceding == 0 || source.character(at: preceding - 1) != 64 else { return nil }
                scoped = nil
            }
        } else if kotlin, let direct = memberCallName(before: call.opening, in: source), direct.explicit {
            guard let member = call.memberScope, let owner = memberTypes[member.owner],
                  let opener = member.caller, let caller = memberMethods[opener],
                  isPlainKotlinFunction(caller.entry, in: source) else { return nil }
            let length = member.owner - owner.entry.offset
            guard (1...2_048).contains(length),
                  let kind = source.substring(with: .init(location: owner.entry.offset, length: length))
                    .split(whereSeparator: \.isWhitespace).first, ["class", "object"].contains(kind)
            else { return nil }
            name = direct.name
            pythonMember = nil
            kotlinReceiverScope = owner.entry.offset..<owner.end
            let matches = declarations.filter { entry in
                entry.title.utf16.elementsEqual(name.utf16)
                    && entry.parametersOffset.flatMap { memberDeclarations[$0] } == member.owner
            }
            guard matches.allSatisfy({ isPlainKotlinFunction($0, in: source) }) else { return nil }
            scoped = matches
        } else if dart, let direct = memberCallName(before: call.opening, in: source), direct.explicit {
            guard let method = EditorDartSyntax.instanceMethod(named: direct.name, at: direct.offset, in: source, outline: outline)
            else { return nil }
            name = direct.name
            dartInstanceScope = method.owner
            pythonMember = nil
            scoped = [method.entry]
        } else if script, let range = EditorJavaScriptStructure.constructedName(before: call.opening, in: source, ignoring: codeTokens) {
            let spelling = source.substring(with: range)
            let owners = scriptClasses.filter { $0.value.scope.entry.title.utf16.elementsEqual(spelling.utf16) }
            guard call.topLevel, !hasScriptDecorator, owners.count == 1, let owner = owners.first,
                  owner.value.scope.end <= range.location,
                  let entries = constructors[owner.key], entries.count == 1, let constructor = entries.first,
                  let parameters = constructor.parametersOffset, let (_, closing) = signatures[parameters],
                  let body = EditorJavaScriptStructure.bodyOpening(after: closing, in: source, ignoring: codeTokens),
                  closedFunctionBodies.contains(body),
                  !hasConflictingCallBinding(spelling, in: source, within: 0..<source.length,
                      keeping: [owner.value.name.location, range.location], argumentEnds: checkedArgumentEnds,
                      blockingTokens: codeTokens, cancelled: cancelled)
            else { return nil }
            name = spelling
            pythonMember = nil
            scriptConstructor = true
            scoped = [constructor]
        } else if let direct = directName(before: call.opening, forCall: true) {
            name = direct
            if python, outline.entries.contains(where: { $0.kind == .type && $0.title == name }) {
                let lines = EditorLineIndex(text)
                guard call.topLevel, let range = identifierRange(before: call.opening, in: source),
                      let initializer = pythonInitializer(named: name, at: range, in: source, lines: lines,
                          argumentEnds: checkedArgumentEnds, cancelled: cancelled) else { return nil }
                pythonConstructor = true
                pythonMember = (.instance, lines)
                scoped = [initializer]
            } else if swift, outline.entries.contains(where: { $0.kind == .type && $0.title == name }) {
                guard call.topLevel, let range = identifierRange(before: call.opening, in: source),
                      let initializer = checkedSwiftInitializer(at: range, in: source, declarations: declarations,
                          fileCalls: swiftFileCalls, cancelled: cancelled) else { return nil }
                swiftConstructor = true
                pythonMember = nil
                scoped = [initializer]
            } else {
                pythonMember = nil
                scoped = nil
            }
        } else if python, let range = identifierRange(before: call.opening, in: source) {
            let lines = EditorLineIndex(text)
            name = source.substring(with: range)
            if let resolved = outline.pythonReceiverMembers(for: range, in: source, lines: lines), !resolved.declarations.isEmpty {
                pythonMember = (resolved.receiver, lines)
                scoped = resolved.declarations
            } else if call.topLevel, let method = checkedPythonAssignedMethod(named: name, at: range, in: source, lines: lines,
                fileCalls: pythonFileCalls, argumentEnds: checkedArgumentEnds, cancelled: cancelled) {
                pythonQualifiedMethod = true
                pythonMember = (.instance, lines)
                scoped = [method]
            } else {
                guard call.topLevel, let method = checkedPythonQualifiedMethod(named: name, at: range, in: source, lines: lines,
                    argumentEnds: checkedArgumentEnds, cancelled: cancelled) else { return nil }
                pythonQualifiedMethod = true
                pythonMember = (method.kind == .classMethod ? .type : nil, lines)
                scoped = [method.entry]
            }
        } else if language == .go, let range = identifierRange(before: call.opening, in: source) {
            guard let method = checkedGoReceiverMethod(at: range, in: source, cancelled: cancelled) else { return nil }
            name = method.title
            pythonMember = nil
            scoped = [method]
        } else if language == .swift, let range = identifierRange(before: call.opening, in: source) {
            guard let resolved = outline.receiverDeclarations(for: range, in: source, lines: .init(text),
                language: .swift, tokens: codeTokens), !resolved.isEmpty else { return nil }
            name = source.substring(with: range)
            pythonMember = nil
            scoped = resolved
        } else { return nil }
        if script, let closedCall, EditorJavaScriptStructure.isFollowedByBody(closedCall.end, in: source, ignoring: codeTokens) { return nil }
        let empty = includeArgumentTemplates && Self.supportsArgumentTemplates(language)
            ? emptyArguments(after: call.opening, name: name, in: source) : nil
        if includeArgumentTemplates && empty == nil { return nil }
        if kotlinTemplate {
            guard let end = closedCall?.end,
                  kotlinCallIsDirect(name, call: call, end: end, in: source, receiverScope: kotlinReceiverScope) else { return nil }
            if kotlinReceiverScope == nil, !call.topLevel {
                guard let caller = call.topLevelCaller, let (group, close) = signatures[caller],
                      let parameters = group.parameters(in: source, through: close),
                      parameters.allSatisfy({ EditorArgumentTemplate.kotlinBinding($0).map { $0.name != name } == true })
                else { return nil }
            }
        }
        if dart, dartInstanceScope == nil, !call.topLevel {
            guard let caller = call.topLevelCaller, let (group, close) = signatures[caller],
                  let formals = EditorDartSyntax.formals(in: source, arguments: (group.opening + 1)..<close, tokens: codeTokens),
                  !formals.contains(where: { $0.name.utf16.elementsEqual(name.utf16) }) else { return nil }
        }
        let arguments = call.segments(in: source, through: caret)
        let writtenLabel = arguments.last.flatMap(argumentLabel)
        let priorLabels = arguments.dropLast().map(argumentLabel)
        let hasSpread = [.python, .kotlin].contains(language) && arguments.contains { $0.hasPrefix("*") }
        let position = call.hasSpread || cFamily && arguments.contains(where: { $0.hasSuffix("...") }) ? nil : call.argument

        var candidates: [Candidate] = []
        func matchesName(_ candidate: String) -> Bool {
            if php { return candidate.lowercased() == name.lowercased() }
            return candidate.utf16.elementsEqual(name.utf16)
        }
        let namedDeclarations = scoped ?? declarations.filter { entry in
            guard matchesName(entry.title), !dart || entry.depth == 0 else { return false }
            if swift, entry.title == "init" { return false }
            if zig, let parameters = entry.parametersOffset {
                return entry.depth == 0 && entry.bodyOpening != nil && signatures[parameters]?.group.topLevel == true
            }
            return language != .go || goDeclarationHeader(entry, in: source)?.utf16.elementsEqual(entry.title.utf16) == true
        }
        if ruby {
            guard namedDeclarations.count == 1, let definition = namedDeclarations.first,
                  definition.offset < call.opening,
                  outline.entries.filter({ $0.kind == .function && matchesName($0.title) }).count == 1 else { return nil }
        }
        if wgsl {
            guard namedDeclarations.count == 1, outline.entries.filter({ matchesName($0.title) }).count == 1,
                  let callName = identifierRange(before: call.opening, in: source),
                  let caller = outline.scope(containing: callName), let parameters = caller.entry.parametersOffset,
                  parameters < callName.location,
                  !hasConflictingCallBinding(name, in: source, within: parameters..<callName.location, keeping: [],
                    argumentEnds: checkedArgumentEnds, cancelled: cancelled) else { return nil }
        }
        if lua {
            guard namedDeclarations.count == 1, let entry = namedDeclarations.first, entry.depth == 0,
                  let modifier = identifierRange(before: entry.offset, in: source), source.substring(with: modifier) == "local",
                  let declaration = entry.parametersOffset.flatMap({ identifierRange(before: $0, in: source) }),
                  let callName = identifierRange(before: call.opening, in: source),
                  outline.scopes.contains(where: { $0.entry.offset == entry.offset && $0.end <= callName.location }),
                  !hasConflictingCallBinding(name, in: source, within: 0..<source.length, keeping: [declaration.location, callName.location],
                    argumentEnds: checkedArgumentEnds, cancelled: cancelled) else { return nil }
        }
        if includeArgumentTemplates && (python || php || script || scopedMembers || kotlinTemplate || dart || rOrJuliaTemplate || cFamilyTemplate || language == .go),
           namedDeclarations.count != 1 { return nil }
        if zig {
            guard namedDeclarations.count == 1, let declaration = namedDeclarations.first,
                  let declaredOffset = declaration.parametersOffset,
                  let declaredName = identifierRange(before: declaredOffset, in: source),
                  let calledName = identifierRange(before: call.opening, in: source),
                  let caller = outline.scope(containing: calledName), caller.entry.depth == 0,
                  caller.entry.kind == .function || caller.entry.kind == .heading,
                  let opener = caller.openingOffset, opener < calledName.location, zigFileBraces.contains(opener)
            else { return nil }
            let scope = zigNamespace.map { $0.entry.offset..<$0.end } ?? 0..<source.length
            guard !hasConflictingCallBinding(name, in: source, within: scope,
                    keeping: [declaredName.location, calledName.location], argumentEnds: checkedArgumentEnds, cancelled: cancelled)
            else { return nil }
        }
        if cFamilyTemplate {
            guard let declaration = namedDeclarations.first, let callName = identifierRange(before: call.opening, in: source),
                  let empty, call.topLevelCaller != nil, closedCall?.end == NSMaxRange(empty),
                  declaration.offset < callName.location,
                  admitsCFamilyCall(at: callName.location, in: source),
                  hasUnconditionalCFamilyBinding(declaration: declaration.offset, call: callName.location, in: source),
                  !hasConflictingCallBinding(name, in: source, within: 0..<source.length,
                    keeping: [declaration.offset, callName.location], argumentEnds: checkedArgumentEnds, cancelled: cancelled)
            else { return nil }
        }
        if rOrJuliaTemplate {
            guard let declaration = namedDeclarations.first, let closing = closedCall?.end,
                  !julia || declarations.filter({ $0.title == name }).count == 1,
                  allowsRJuliaArgumentTemplate(name, at: call, closing: closing, declaration: declaration,
                    source: source, commentsEndingAt: rComments, argumentEnds: checkedArgumentEnds, cancelled: cancelled) else { return nil }
        }
        if includeArgumentTemplates && language == .rust && namedDeclarations.filter({ admits($0, in: source) }).count != 1 {
            return nil
        }
        for entry in namedDeclarations {
            guard !cancelled() else { return nil }
            guard let offset = entry.parametersOffset, let (group, end) = signatures[offset] else { continue }
            let parameterNameStart = entry.pythonTypeParameters?.lowerBound ?? entry.goTypeParameters?.lowerBound ?? offset
            if !r {
                guard let declaredName = directName(before: parameterNameStart, forCall: false) else { continue }
                let matchesDeclaration = if pythonConstructor { declaredName == "__init__" }
                    else if scriptConstructor { declaredName == "constructor" }
                    else if swiftConstructor { declaredName == "init" }
                    else { matchesName(declaredName) }
                guard matchesDeclaration else { continue }
            }
            if entry.pythonTypeParameters != nil, pythonMember == nil {
                guard let declaration = pythonDeclarationName(entry, in: source),
                      let called = identifierRange(before: call.opening, in: source),
                      declaration.location < called.location,
                      !hasConflictingCallBinding(name, in: source, within: 0..<called.location, keeping: [declaration.location],
                          argumentEnds: checkedArgumentEnds, cancelled: cancelled) else { continue }
            }
            if let clause = entry.goTypeParameters {
                guard let declaration = identifierRange(before: clause.lowerBound, in: source),
                      let called = identifierRange(before: call.opening, in: source),
                      !hasConflictingCallBinding(name, in: source, within: 0..<called.location, keeping: [declaration.location],
                          argumentEnds: checkedArgumentEnds, cancelled: cancelled) else { continue }
            }
            if let pythonMember, let receiver = pythonMember.receiver {
                guard let target = outline.pythonMethodReceiver(of: entry, in: source, lines: pythonMember.lines),
                      receiver == .instance || target == .type else { continue }
            } else if pythonMember == nil, !scopedMembers, !scriptConstructor, !swiftConstructor,
                      zigNamespace == nil, !admits(entry, in: source) { continue }
            let declaredParameters = group.parameters(in: source, through: end)
            if wgsl, declaredParameters == nil { continue }
            if lua {
                guard let declaredParameters, EditorLuaSyntax.positionalFormals(declaredParameters) != nil,
                      declaredParameters.isEmpty || group.segments(in: source, through: end).last != "" else { continue }
            }
            let omitsPythonReceiver = pythonMember?.receiver != nil
            let parameters = omitsPythonReceiver ? declaredParameters.map { Array($0.dropFirst()) } : declaredParameters
            let dartFormals = dart && (group.topLevel || dartInstanceScope != nil)
                ? EditorDartSyntax.formals(in: source, arguments: (offset + 1)..<end, tokens: codeTokens) : nil
            if dartInstanceScope != nil, dartFormals == nil { continue }
            let template: EditorArgumentTemplate? = if empty != nil, dart {
                if let dartFormals, let callName = identifierRange(before: call.opening, in: source),
                   !hasConflictingCallBinding(name, in: source, within: dartInstanceScope ?? 0..<source.length,
                       keeping: [entry.offset, callName.location], argumentEnds: checkedArgumentEnds,
                       ignoringMemberOccurrences: dartInstanceScope == nil, cancelled: cancelled) {
                    .init(dart: dartFormals)
                } else { nil }
            } else if empty != nil, rOrJuliaTemplate, group.topLevel, !group.uncertain,
                      !tokens.contains(where: { $0.kind == .comment && (offset..<end).contains($0.range.location) }) {
                if r, let declaredParameters { .init(r: declaredParameters) }
                else if julia {
                    .init(julia: group.segments(in: source, through: end), keywordStart: group.juliaKeywordStart,
                        defaulted: group.defaultedParameters)
                } else { nil }
            } else if empty != nil, !rOrJuliaTemplate, let declaredParameters {
                if python {
                    pythonArgumentTemplate(declaredParameters, in: group, through: end, entry: entry, source: source,
                        isCheckedMember: pythonMember != nil, omittingImplicitReceiver: omitsPythonReceiver)
                } else if ruby {
                    if call.topLevel, group.topLevel, previousCodeEnd(before: entry.offset, in: source) == 0,
                       let name = identifierRange(before: call.opening, in: source),
                       !tokens.contains(where: { $0.kind == .comment && (offset..<end).contains($0.range.location) }),
                       EditorRubySyntax.hasSimpleMethodEnd(after: end, before: name.location, in: source, tokens: tokens) {
                        .init(ruby: declaredParameters)
                    } else { nil }
                } else if php {
                    phpArgumentTemplate(declaredParameters, in: group, through: end, entry: entry,
                        source: source, bodies: closedFunctionBodies)
                } else if kotlinTemplate {
                    kotlinArgumentTemplate(declaredParameters, in: group, through: end, entry: entry,
                        source: source, directMember: kotlinReceiverScope != nil)
                } else if language == .go {
                    goArgumentTemplate(declaredParameters, in: group, through: end, entry: entry)
                } else if zig {
                    .init(zig: declaredParameters)
                } else if language == .rust {
                    rustArgumentTemplate(declaredParameters, in: group, through: end, entry: entry)
                } else if java {
                    .init(java: declaredParameters)
                } else if cSharp {
                    .init(csharp: declaredParameters)
                } else if lua {
                    .init(lua: declaredParameters)
                } else if cFamilyTemplate {
                    if group.topLevel, group.segments(in: source, through: end).last != "",
                       !tokens.contains(where: { $0.kind == .comment && (offset..<end).contains($0.range.location) }) {
                        .init(cFamily: declaredParameters, language: language, defaulted: group.defaultedParameters)
                    } else { nil }
                } else if script {
                    scriptArgumentTemplate(declaredParameters, in: group, through: end, entry: entry,
                        source: source, tokens: codeTokens, bodies: closedFunctionBodies, constructor: scriptConstructor)
                } else { .init(swift: declaredParameters) }
            } else { nil }
            if includeArgumentTemplates && template == nil { continue }
            let highlight: String?
            if script {
                highlight = parameters.flatMap { Self.scriptParameter(in: $0, position: position, typed: language == .typescript) }
            } else if ruby {
                highlight = parameters.flatMap { EditorRubySyntax.callParameter(formals: $0, arguments: arguments, position: position) }
            } else if php {
                highlight = parameters.flatMap { Self.phpParameter(in: $0, arguments: arguments, position: position) }
            } else if r {
                if let parameters, let position, closedCall?.group.uncertain != true {
                    let allArguments = closedCall.map { $0.group.segments(in: source, through: $0.end) } ?? arguments
                    highlight = EditorRSyntax.callParameter(formals: parameters, arguments: allArguments, active: position - 1)
                } else { highlight = nil }
            } else if julia {
                if let position, !group.uncertain, closedCall?.group.uncertain != true {
                    let allArguments = closedCall.map { $0.group.segments(in: source, through: $0.end) } ?? arguments
                    highlight = EditorJuliaSyntax.callParameter(formals: group.segments(in: source, through: end),
                        keywordFormal: group.juliaKeywordStart, arguments: allArguments,
                        keywordArgument: closedCall?.group.juliaKeywordStart ?? call.juliaKeywordStart, active: position - 1)
                } else { highlight = nil }
            } else if language == .go {
                highlight = parameters.flatMap { Self.goParameter(in: $0, arguments: arguments, position: call.argument) }
            } else if let dartFormals {
                if let writtenLabel { highlight = dartFormals.first { $0.isNamed && $0.name == writtenLabel }?.declaration }
                else if let position, priorLabels.allSatisfy({ $0 == nil }) {
                    let positional = dartFormals.filter { !$0.isNamed }
                    highlight = positional.indices.contains(position - 1) ? positional[position - 1].declaration : nil
                } else { highlight = nil }
            } else if dart {
                highlight = nil
            } else if java, let parameters, let position {
                let receiver = parameters.first?.split(whereSeparator: \.isWhitespace).last
                let ordered = receiver == "this" || receiver?.hasSuffix(".this") == true ? parameters.dropFirst() : parameters[...]
                if position <= ordered.count { highlight = ordered[ordered.startIndex + position - 1] }
                else { highlight = ordered.last.flatMap { EditorJavaOutline.argumentBinding($0)?.variadic == true ? $0 : nil } }
            } else if cSharp, let parameters {
                highlight = Self.cSharpParameter(in: parameters, position: position, label: writtenLabel, priorLabels: priorLabels)
            } else if cFamily, let parameters, let position, parameters != ["void"] {
                if parameters.indices.contains(position - 1) { highlight = parameters[position - 1] }
                else { highlight = parameters.last == "..." ? "..." : nil }
            } else if lua, let parameters, let position {
                highlight = parameters.indices.contains(position - 1) ? parameters[position - 1] : (parameters.last == "..." ? "..." : nil)
            } else if wgsl {
                highlight = parameters.flatMap { formals in
                    position.flatMap { formals.indices.contains($0 - 1) ? formals[$0 - 1] : nil }
                }
            } else if let parameters, let writtenLabel {
                let searchable = language == .python && parameters.contains("/")
                    ? parameters.drop { $0 != "/" }.dropFirst() : parameters[...]
                let labeled = searchable.filter { parameterLabel($0) == writtenLabel }
                highlight = labeled.count == 1 ? labeled[0] : nil
            } else if !cFamily, !hasSpread, let parameters, let position {
                let ordered = parameters.filter { language != .python || $0 != "/" }
                let prefix = ordered.prefix(position)
                let aligned = zip(priorLabels, prefix).allSatisfy { label, parameter in
                    label == nil || language != .python && label == parameterLabel(parameter)
                }
                let variadic = prefix.contains { parameter in
                    switch language {
                    case .python: return parameter.hasPrefix("*")
                    case .kotlin: return parameter.split(whereSeparator: \.isWhitespace).first == "vararg"
                    case .rust: return parameter.hasSuffix("...")
                    default: return false
                    }
                }
                highlight = aligned && !variadic && prefix.count == position ? prefix.last : nil
            } else { highlight = nil }
            let signature: String
            if pythonConstructor || pythonQualifiedMethod {
                guard let parameters else { continue }
                let visible = parameters.first == "/" ? parameters.dropFirst() : parameters[...]
                signature = "(" + visible.map(Self.oneLine).joined(separator: ", ") + ")"
            } else {
                signature = Self.oneLine(source.substring(with: .init(location: offset, length: end - offset + 1)))
            }
            let displayName = zigNamespace.map { $0.entry.title + "." + name } ?? (php ? entry.title : name)
            let typeParameters = pythonConstructor
                ? outline.scope(containing: .init(location: entry.offset, length: 0), includesStart: false)?.entry.pythonTypeParameters
                : entry.pythonTypeParameters ?? entry.goTypeParameters
            let generic = typeParameters.map {
                Self.oneLine(source.substring(with: .init(location: $0.lowerBound, length: $0.count)))
            } ?? ""
            candidates.append(.init(signature: displayName + generic + signature, parameter: highlight.map(Self.oneLine),
                entry: entry, argumentTemplate: template))
        }
        candidates.sort { abs($0.entry.offset - caret) < abs($1.entry.offset - caret) }
        let displayedPosition = julia && call.juliaKeywordStart == 1 && arguments.first == "" ? position.map { $0 - 1 } : position
        return .init(name: name, argument: displayedPosition, candidates: Array(candidates.prefix(8)),
                     hasMore: candidates.count > 8, emptyArguments: empty)
    }

    private func emptyArguments(after opener: Int, name: String, in source: NSString) -> NSRange? {
        guard let range = EditorArgumentTemplate.emptyInterior(at: caret, in: source),
              range.location == opener + 1 else { return nil }
        var nameEnd = opener
        while nameEnd > 0, language == .dart || language == .csharp ? EditorLexicalCursor.white(source.character(at: nameEnd - 1))
                                            : EditorLexicalCursor.horizontal(source.character(at: nameEnd - 1)) { nameEnd -= 1 }
        var previous = nameEnd - name.utf16.count
        while previous > 0, EditorLexicalCursor.horizontal(source.character(at: previous - 1)) { previous -= 1 }
        if language == .python && previous > 0 && source.character(at: previous - 1) == 64 { return nil }
        let end = previous
        while previous > 0, EditorLexicalCursor.asciiIdentifierContinuation(source.character(at: previous - 1)) { previous -= 1 }
        let preceding = source.substring(with: .init(location: previous, length: end - previous))
        if language == .rust && preceding == "fn" { return nil }
        if language == .dart && ["new", "const"].contains(preceding) { return nil }
        guard !(language == .python ? ["def", "class"] : ["func", "macro", "case"]).contains(preceding) else { return nil }
        return range
    }

    private func admitsCFamilyCall(at name: Int, in source: NSString) -> Bool {
        let line = source.lineRange(for: .init(location: name, length: 0))
        guard !source.substring(with: .init(location: line.location, length: name - line.location))
            .trimmingCharacters(in: .whitespaces).hasPrefix("#") else { return false }
        var position = name
        while position > 0, EditorLexicalCursor.white(source.character(at: position - 1)) { position -= 1 }
        guard position > 0 else { return false }
        // A call at a statement, assignment, or return site. A type or a
        // qualified prefix can instead introduce a declaration or member.
        if [59, 61, 123, 125].contains(source.character(at: position - 1)) { return true }
        let end = position
        while position > 0, EditorLexicalCursor.asciiIdentifierContinuation(source.character(at: position - 1)) { position -= 1 }
        return ["return", "co_return"].contains(source.substring(with: .init(location: position, length: end - position)))
    }

    private func hasUnconditionalCFamilyBinding(declaration: Int, call: Int, in source: NSString) -> Bool {
        var depth = 0
        var unconditionalDeclaration: Bool?
        for token in tokens where token.kind == .keyword && token.range.location < call {
            guard source.character(at: token.range.location) == 35 else { continue }
            if token.range.location > declaration, unconditionalDeclaration == nil { unconditionalDeclaration = depth == 0 }
            let directive = source.substring(with: token.range).dropFirst().trimmingCharacters(in: .whitespaces)
            if ["if", "ifdef", "ifndef"].contains(directive) { depth += 1 }
            if directive == "endif" {
                guard depth > 0 else { return false }
                depth -= 1
            }
        }
        return depth == 0 && unconditionalDeclaration != false
    }

    private func allowsRJuliaArgumentTemplate(_ name: String, at call: Group, closing: Int,
        declaration: EditorDocumentOutline.Entry, source: NSString, commentsEndingAt: [Int: Int],
        argumentEnds: [Int: Int], cancelled: @Sendable () -> Bool) -> Bool {
        guard call.topLevel, declaration.depth == 0,
              outline.scope(containing: .init(location: call.opening, length: 0), includesStart: false) == nil else { return false }
        let start: Int
        if language == .r {
            guard let nameRange = EditorRSyntax.directCallNameRange(before: call.opening, in: source, commentsEndingAt: commentsEndingAt),
                  outline.scopes.contains(where: { $0.entry.offset == declaration.offset }) else { return false }
            start = nameRange.location
            let limit = max(0, start - 512)
            var prior = start
            while prior > limit {
                if EditorLexicalCursor.white(source.character(at: prior - 1)) { prior -= 1 }
                else if let comment = commentsEndingAt[prior], comment >= limit { prior = comment }
                else { break }
            }
            // Native and custom pipes can supply an implicit first argument.
            guard prior > limit || limit == 0, prior == 0 || ![37, 62].contains(source.character(at: prior - 1)) else { return false }
        } else {
            start = call.opening - name.utf16.count
            let line = source.lineRange(for: .init(location: declaration.offset, length: 0))
            let prefix = source.substring(with: .init(location: line.location, length: declaration.offset - line.location))
                .trimmingCharacters(in: .whitespaces)
            guard prefix.isEmpty || prefix == "function" && outline.scopes.contains(where: { $0.entry.offset == declaration.offset }),
                  EditorJuliaSyntax.areTopLevel([declaration.offset, start], in: text, tokens: tokens, cancelled: cancelled)
            else { return false }
            let limit = min(source.length, closing + 512)
            var next = closing + 1
            while next < limit {
                if EditorLexicalCursor.white(source.character(at: next)) { next += 1 }
                else if let comment = tokens.first(where: { $0.kind == .comment && $0.range.location == next }) {
                    next = NSMaxRange(comment.range)
                } else { break }
            }
            guard next < limit || next == source.length else { return false }
            if next < source.length, [58, 61].contains(source.character(at: next)) { return false }
            if next + 2 <= source.length, source.substring(with: .init(location: next, length: 2)) == "do",
                next + 2 == source.length || !EditorLexicalCursor.asciiIdentifierContinuation(source.character(at: next + 2)) {
                return false
            }
        }
        return !hasConflictingCallBinding(name, in: source, within: 0..<source.length, keeping: [declaration.offset, start],
            argumentEnds: argumentEnds, cancelled: cancelled)
    }

    private func pythonArgumentTemplate(_ parameters: [String], in group: Group, through end: Int,
                                        entry: EditorDocumentOutline.Entry, source: NSString,
                                        isCheckedMember: Bool, omittingImplicitReceiver: Bool) -> EditorArgumentTemplate? {
        guard outline.scopes.contains(where: { $0.entry.offset == entry.offset }) else { return nil }
        if !isCheckedMember {
            let line = source.lineRange(for: .init(location: entry.offset, length: 0))
            guard entry.offset < caret, entry.depth == 0, !EditorLexicalCursor.horizontal(source.character(at: line.location))
            else { return nil }
        }
        // A bare lambda can own commas at the same depth as the parameter list.
        for token in tokens where group.opening < token.range.location && token.range.location < end {
            if token.kind == .comment || token.kind == .keyword && source.substring(with: token.range) == "lambda" { return nil }
        }
        return .init(python: parameters, defaulted: group.defaultedParameters, omittingImplicitReceiver: omittingImplicitReceiver)
    }

    private func checkedPythonClass(named name: String, at call: NSRange, in source: NSString, lines: EditorLineIndex,
                                    argumentEnds: [Int: Int], cancelled: () -> Bool) -> EditorDocumentOutline.Scope? {
        let callLine = source.lineRange(for: call)
        guard source.character(at: callLine.location) != 12,
              !EditorLexicalCursor.horizontal(source.character(at: callLine.location)),
              outline.scope(containing: call, includesStart: false) == nil else { return nil }
        let declarations = outline.entries.filter { $0.kind.isDeclaration && $0.title.utf16.elementsEqual(name.utf16) }
        guard declarations.count == 1, let entry = declarations.first, entry.kind == .type,
              lines.start(ofLine: entry.line) == entry.offset,
              let type = outline.scopes.first(where: { $0.entry == entry }), type.end <= call.location,
              let header = type.pythonDefinition, !header.hasDecorator,
              let typeName = identifierRange(before: entry.pythonTypeParameters?.lowerBound ?? header.headerColon, in: source),
              typeName.location > entry.offset,
              source.substring(with: typeName).utf16.elementsEqual(name.utf16),
              source.substring(with: .init(location: entry.offset, length: typeName.location - entry.offset))
                .trimmingCharacters(in: .whitespaces) == "class",
              !hasConflictingCallBinding(name, in: source, within: 0..<call.location, keeping: [typeName.location],
                  argumentEnds: argumentEnds, cancelled: cancelled) else { return nil }
        return type
    }

    private func pythonDeclarationName(_ entry: EditorDocumentOutline.Entry, in source: NSString) -> NSRange? {
        guard let offset = entry.pythonTypeParameters?.lowerBound ?? entry.parametersOffset,
              let name = identifierRange(before: offset, in: source), name.location > entry.offset,
              source.substring(with: name).utf16.elementsEqual(entry.title.utf16) else { return nil }
        return name
    }

    private func pythonInitializer(named name: String, at call: NSRange, in source: NSString, lines: EditorLineIndex,
                                  argumentEnds: [Int: Int], cancelled: () -> Bool) -> EditorDocumentOutline.Entry? {
        guard let type = checkedPythonClass(named: name, at: call, in: source, lines: lines,
            argumentEnds: argumentEnds, cancelled: cancelled) else { return nil }
        let methods = outline.scopes.filter { $0.pythonDefinition?.directOwner == type.entry.offset && $0.entry.kind == .function
            && $0.entry.title == "__init__" }
        guard methods.count == 1, let method = methods.first, method.pythonDefinition?.hasDecorator == false,
              let methodName = pythonDeclarationName(method.entry, in: source),
              let methodLine = lines.start(ofLine: method.entry.line),
              source.substring(with: .init(location: methodLine, length: method.entry.offset - methodLine))
                .allSatisfy({ $0 == " " || $0 == "\t" }),
              outline.pythonMethodReceiver(of: method.entry, in: source, lines: lines) == .instance
        else { return nil }
        // Direct assignments and custom allocation can replace the signature.
        let classAndFollowingCode = type.entry.offset..<call.location
        guard !hasConflictingCallBinding("__init__", in: source, within: classAndFollowingCode, keeping: [methodName.location],
                  argumentEnds: [:], cancelled: cancelled),
              !hasConflictingCallBinding("__new__", in: source, within: classAndFollowingCode, keeping: [],
                  argumentEnds: [:], cancelled: cancelled) else { return nil }
        return method.entry
    }

    private func checkedPythonQualifiedMethod(named name: String, at member: NSRange, in source: NSString, lines: EditorLineIndex,
        argumentEnds: [Int: Int], cancelled: () -> Bool)
        -> (entry: EditorDocumentOutline.Entry, kind: EditorDocumentOutline.Scope.PythonDefinition.MethodDecorator.Kind)? {
        guard let receiver = pythonQualifier(before: member, in: source),
              let type = checkedPythonClass(named: source.substring(with: receiver), at: receiver, in: source, lines: lines,
                  argumentEnds: argumentEnds, cancelled: cancelled) else { return nil }
        let methods = outline.scopes.filter { $0.pythonDefinition?.directOwner == type.entry.offset
            && $0.entry.kind == .function && $0.entry.title.utf16.elementsEqual(name.utf16) }
        guard methods.count == 1, let method = methods.first, let decorator = method.pythonDefinition?.methodDecorator,
              let methodName = pythonDeclarationName(method.entry, in: source),
              !hasConflictingCallBinding(name, in: source, within: type.entry.offset..<type.end, keeping: [methodName.location],
                  argumentEnds: [:], cancelled: cancelled) else { return nil }
        let checkedDecorators = Set(outline.scopes.compactMap { scope in
            scope.pythonDefinition?.methodDecorator.flatMap { $0.kind == decorator.kind ? $0.offset : nil }
        })
        guard !hasConflictingCallBinding(decorator.kind.rawValue, in: source, within: 0..<receiver.location, keeping: checkedDecorators,
            argumentEnds: [:], cancelled: cancelled) else { return nil }
        return (method.entry, decorator.kind)
    }

    private func pythonQualifier(before member: NSRange, in source: NSString) -> NSRange? {
        let line = source.lineRange(for: member)
        var dot = member.location
        while dot > line.location, EditorLexicalCursor.horizontal(source.character(at: dot - 1)) { dot -= 1 }
        guard dot > line.location, source.character(at: dot - 1) == 46,
              let receiver = identifierRange(before: dot - 1, in: source), receiver.location >= line.location else { return nil }
        var prior = receiver.location
        while prior > line.location, EditorLexicalCursor.horizontal(source.character(at: prior - 1)) { prior -= 1 }
        guard prior == line.location || ![46, 64].contains(source.character(at: prior - 1)) else { return nil }
        return receiver
    }

    private func checkedPythonAssignedMethod(named name: String, at member: NSRange, in source: NSString, lines: EditorLineIndex,
        fileCalls: Set<Int>, argumentEnds: [Int: Int], cancelled: () -> Bool) -> EditorDocumentOutline.Entry? {
        let use = source.lineRange(for: member)
        guard let receiver = pythonQualifier(before: member, in: source),
              !EditorLexicalCursor.horizontal(source.character(at: use.location)), source.character(at: use.location) != 12,
              outline.scope(containing: receiver, includesStart: false) == nil,
              let line = lines.location(at: receiver.location)?.line, line > 1 else { return nil }
        let variable = source.substring(with: receiver)
        let prefix = variable.utf16.count
        for index in stride(from: line - 2, through: max(0, line - 100), by: -1) {
            if cancelled() { return nil }
            guard let candidate = lines.contentRange(at: index), candidate.length >= prefix + 4, candidate.length <= 512,
                  source.substring(with: .init(location: candidate.location, length: prefix)).utf16.elementsEqual(variable.utf16) else { continue }
            let end = NSMaxRange(candidate)
            func skipSpace(_ start: Int) -> Int {
                var current = start
                while current < end, EditorLexicalCursor.horizontal(source.character(at: current)) { current += 1 }
                return current
            }
            let equals = skipSpace(candidate.location + prefix)
            guard equals < end, source.character(at: equals) == 61 else { continue }
            let classStart = skipSpace(equals + 1)
            guard classStart < end, EditorLexicalCursor.asciiIdentifierStart(source.character(at: classStart)) else { continue }
            var classEnd = classStart + 1
            while classEnd < end, EditorLexicalCursor.asciiIdentifierContinuation(source.character(at: classEnd)) { classEnd += 1 }
            let opener = skipSpace(classEnd), constructor = NSRange(location: classStart, length: classEnd - classStart)
            guard fileCalls.contains(opener), let closing = argumentEnds[opener], closing < end else { continue }
            let after = skipSpace(closing + 1)
            guard after == end || source.character(at: after) == 35,
                  !hasConflictingCallBinding(variable, in: source, within: 0..<receiver.location, keeping: [candidate.location],
                      argumentEnds: argumentEnds, cancelled: cancelled) else { return nil }
            let typeName = source.substring(with: constructor)
            guard let type = checkedPythonClass(named: typeName, at: constructor, in: source, lines: lines,
                      argumentEnds: argumentEnds, cancelled: cancelled),
                  !hasConflictingCallBinding(typeName, in: source, within: NSMaxRange(constructor)..<receiver.location, keeping: [],
                      argumentEnds: argumentEnds, cancelled: cancelled) else { return nil }
            return checkedPlainPythonInstanceMethod(named: name, in: type, source: source, lines: lines, cancelled: cancelled)
        }
        return nil
    }

    private func checkedPlainPythonInstanceMethod(named name: String, in type: EditorDocumentOutline.Scope,
        source: NSString, lines: EditorLineIndex, cancelled: () -> Bool) -> EditorDocumentOutline.Entry? {
        let methods = outline.scopes.filter { $0.pythonDefinition?.directOwner == type.entry.offset
            && $0.entry.kind == .function && $0.entry.title.utf16.elementsEqual(name.utf16) }
        guard methods.count == 1, let method = methods.first, method.pythonDefinition?.hasDecorator == false,
              let methodName = pythonDeclarationName(method.entry, in: source),
              outline.pythonMethodReceiver(of: method.entry, in: source, lines: lines) == .instance else { return nil }
        let scope = type.entry.offset..<type.end
        guard !hasConflictingCallBinding(name, in: source, within: scope, keeping: [methodName.location], argumentEnds: [:],
                      ignoringMemberOccurrences: false, cancelled: cancelled),
              ["__new__", "__getattr__", "__getattribute__"].allSatisfy({ member in
                  !hasConflictingCallBinding(member, in: source, within: scope, keeping: [], argumentEnds: [:], cancelled: cancelled)
              }) else { return nil }
        return method.entry
    }

    private func phpArgumentTemplate(_ parameters: [String], in group: Group, through end: Int,
                                     entry: EditorDocumentOutline.Entry, source: NSString, bodies: Set<Int>) -> EditorArgumentTemplate? {
        guard entry.depth == 0, group.topLevel,
              !tokens.contains(where: { $0.kind == .comment && (group.opening..<end).contains($0.range.location) })
        else { return nil }
        let start = end + 1
        let tail = source.substring(with: .init(location: start, length: min(512, source.length - start))).prefix { $0 != "{" }
        guard bodies.contains(start + tail.utf16.count) else { return nil }
        let qualifier = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        if !qualifier.isEmpty {
            let type = qualifier.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
            guard qualifier.first == ":", !type.isEmpty, EditorArgumentTemplate.admitsPHPType(type) else { return nil }
        }
        return .init(php: parameters, defaulted: group.defaultedParameters)
    }

    private func checkedSwiftInitializer(at call: NSRange, in source: NSString,
        declarations: [EditorDocumentOutline.Entry], fileCalls: Set<Int>, cancelled: () -> Bool) -> EditorDocumentOutline.Entry? {
        let name = source.substring(with: call)
        guard name.utf16.first.map(EditorLexicalCursor.asciiIdentifierStart) == true,
              name.utf16.allSatisfy(EditorLexicalCursor.asciiIdentifierContinuation),
              let previous = previousCodeEnd(before: call.location, in: source),
              previous == 0 || ![46, 64].contains(source.character(at: previous - 1)),
              source.range(of: #"(?m)^[ \t]*(?:@|#[ \t]*(?:if|elseif|else|endif)\b)"#, options: .regularExpression).location == NSNotFound,
              outline.entries.count(where: { $0.kind == .type && $0.title == name }) == 1,
              !declarations.contains(where: { $0.title == name }),
              let owner = outline.scopes.first(where: { $0.entry.kind == .type && $0.entry.title == name && $0.entry.depth == 0 }),
              let opening = owner.openingOffset, opening > owner.entry.offset, opening - owner.entry.offset <= 256,
              owner.end <= call.location else { return nil }
        let header = NSRange(location: owner.entry.offset, length: opening - owner.entry.offset)
        let parts = source.substring(with: header).split(whereSeparator: \.isWhitespace)
        guard parts.count == 2, ["struct", "class"].contains(parts[0]), parts[1] == name else { return nil }
        let typeName = source.range(of: name, options: .literal, range: .init(location: owner.entry.offset + parts[0].utf16.count,
                                                                              length: header.length - parts[0].utf16.count))
        let line = source.lineRange(for: .init(location: owner.entry.offset, length: 0))
        let modifiers = source.substring(with: .init(location: line.location, length: owner.entry.offset - line.location))
            .split(whereSeparator: \.isWhitespace)
        guard typeName.location != NSNotFound,
              modifiers.allSatisfy({ ["public", "internal", "fileprivate", "final"].contains($0) }) else { return nil }

        let initializers = tokens.filter {
            $0.kind == .keyword && $0.range.location > opening && $0.range.location < owner.end && $0.range.length == 4
                && source.substring(with: $0.range) == "init"
        }
        guard initializers.count == 1, let only = initializers.first,
              let initializer = declarations.first(where: { $0.offset == only.range.location }),
              outline.scope(containing: only.range, includesStart: false)?.entry.offset == owner.entry.offset,
              outline.scopes.contains(where: { $0.entry.offset == initializer.offset && $0.openingOffset != nil })
        else { return nil }
        let initLine = source.lineRange(for: only.range)
        let initModifiers = source.substring(with: .init(location: initLine.location, length: initializer.offset - initLine.location))
            .split(whereSeparator: \.isWhitespace)
        guard initModifiers.allSatisfy({ ["public", "internal", "fileprivate"].contains($0) }) else { return nil }
        var allowed = Set([typeName.location, call.location])
        for opener in fileCalls {
            guard !cancelled() else { return nil }
            guard let use = identifierRange(before: opener, in: source), source.substring(with: use) == name,
                  use.location >= owner.end, let preceding = previousCodeEnd(before: use.location, in: source) else { continue }
            let lineStart = source.lineRange(for: use).location
            if preceding <= lineStart || [40, 44, 59, 61, 91].contains(source.character(at: preceding - 1)) {
                allowed.insert(use.location)
            }
        }
        return hasConflictingCallBinding(name, in: source, within: 0..<source.length, keeping: allowed,
            argumentEnds: [:], cancelled: cancelled) ? nil : initializer
    }

    private func admits(_ entry: EditorDocumentOutline.Entry, in source: NSString) -> Bool {
        if Self.isCFamily(language) || language == .wgsl {
            return entry.bodyOpening != nil && outline.scopes.contains { $0.entry.offset == entry.offset }
        }
        if language == .rust {
            guard outline.scopes.contains(where: { $0.entry.offset == entry.offset }),
                  rustModule(containing: entry.offset, in: source) == rustModule(containing: caret, in: source) else { return false }
        }
        if let owner = outline.scope(containing: .init(location: entry.offset, length: 0), includesStart: false) {
            // Python class members are not local functions in the class's methods.
            if language == .python, owner.entry.kind != .function { return false }
            if language == .rust, owner.entry.kind == .type, !isRustModule(owner, in: source) { return false }
            return (owner.entry.offset..<owner.end).contains(caret)
        }
        if language == .python {
            // A declaration with indentation needs a recognized lexical owner.
            let line = source.lineRange(for: .init(location: entry.offset, length: 0))
            return !EditorLexicalCursor.horizontal(source.character(at: line.location))
        }
        if language == .julia, entry.depth > 0 { return false }
        return true
    }

    private func goArgumentTemplate(_ parameters: [String], in group: Group, through end: Int,
                                    entry: EditorDocumentOutline.Entry) -> EditorArgumentTemplate? {
        guard entry.depth == 0, group.topLevel,
              outline.scopes.contains(where: { $0.entry.offset == entry.offset && $0.openingOffset.map { $0 > end } == true }),
              !tokens.contains(where: { $0.kind == .comment && (group.opening..<end).contains($0.range.location) })
        else { return nil }
        return .init(go: parameters)
    }

    /// Accept an explicit receiver of the current method and a plain
    /// declaration on its local struct.
    private func checkedGoReceiverMethod(at member: NSRange, in source: NSString, cancelled: () -> Bool) -> EditorDocumentOutline.Entry? {
        let line = source.lineRange(for: member)
        func beforeHorizontalSpace(_ end: Int) -> Int {
            var cursor = end
            while cursor > line.location, EditorLexicalCursor.horizontal(source.character(at: cursor - 1)) { cursor -= 1 }
            return cursor
        }
        let period = beforeHorizontalSpace(member.location) - 1
        guard period >= line.location, source.character(at: period) == 46,
              let receiver = identifierRange(before: period, in: source), receiver.location >= line.location else { return nil }
        guard let preceding = previousCodeEnd(before: receiver.location, in: source),
              preceding == 0 || source.character(at: preceding - 1) != 46,
              let caller = outline.scope(containing: member), let opening = caller.openingOffset, opening < receiver.location,
              let binding = goMethodBinding(caller.entry, in: source), let identifier = binding.receiver,
              source.substring(with: receiver).utf16.elementsEqual(identifier.utf16),
              let parameters = caller.entry.parametersOffset, parameters < opening,
              !hasConflictingCallBinding(identifier, in: source, within: parameters..<receiver.location, keeping: [],
                  argumentEnds: [:], allowingMemberAccess: true, cancelled: cancelled) else { return nil }
        let types = outline.entries.filter { $0.kind.isDeclaration && $0.title.utf16.elementsEqual(binding.base.utf16) }
        guard types.count == 1, let type = types.first, type.kind == .type, type.depth == 0,
              let typeOpening = outline.scopes.first(where: { $0.entry == type })?.openingOffset,
              (1...512).contains(typeOpening - type.offset),
              source.substring(with: .init(location: type.offset, length: typeOpening - type.offset))
                .split(whereSeparator: \.isWhitespace).map(String.init) == ["type", binding.base, "struct"]
        else { return nil }
        let memberName = source.substring(with: member)
        let matches = outline.scopes.lazy.map(\.entry).filter { entry in
            entry.title.utf16.elementsEqual(memberName.utf16)
                && goMethodBinding(entry, in: source)?.base.utf16.elementsEqual(binding.base.utf16) == true
        }.prefix(2)
        return matches.count == 1 ? matches.first : nil
    }

    private func previousCodeEnd(before position: Int, in source: NSString) -> Int? {
        // Selectors may continue after a comment or a newline following a dot.
        let lowerBound = max(0, position - 512)
        var end = position
        while end > lowerBound {
            if EditorLexicalCursor.white(source.character(at: end - 1)) { end -= 1 }
            else if let trivia = tokens.last(where: { $0.kind == .comment && NSMaxRange($0.range) == end }) {
                end = trivia.range.location
            } else { return end }
        }
        return lowerBound == 0 ? end : nil
    }

    private func checkedZigNamespace(before dot: Int, in source: NSString, fileBraces: Set<Int>,
                                     argumentEnds: [Int: Int], cancelled: () -> Bool) -> EditorDocumentOutline.Scope? {
        guard let receiver = identifierRange(before: dot, in: source),
              let preceding = previousCodeEnd(before: receiver.location, in: source),
              preceding == 0 || ![46, 64].contains(source.character(at: preceding - 1)) else { return nil }
        let name = source.substring(with: receiver)
        let matches = outline.scopes.filter { scope in
            scope.entry.kind == .type && scope.entry.depth == 0 && scope.entry.title.utf16.elementsEqual(name.utf16)
                && scope.openingOffset.map(fileBraces.contains) == true
        }
        guard matches.count == 1, let owner = matches.first, let opener = owner.openingOffset,
              (1...512).contains(opener - owner.entry.offset) else { return nil }
        let header = NSRange(location: owner.entry.offset, length: opener - owner.entry.offset)
        let words = source.substring(with: header).replacingOccurrences(of: "=", with: " = ")
            .split(whereSeparator: \.isWhitespace).map(String.init)
        var end = owner.end
        while end < source.length, EditorLexicalCursor.white(source.character(at: end)) { end += 1 }
        guard words == ["const", name, "=", "struct"], end < source.length,
              source.character(at: end) == 59 else { return nil }
        let start = owner.entry.offset + 5
        let declared = source.range(of: name, options: .literal, range: .init(location: start, length: opener - start))
        guard declared.location != NSNotFound,
              !hasConflictingCallBinding(name, in: source, within: 0..<source.length,
                keeping: [declared.location, receiver.location], argumentEnds: argumentEnds,
                allowingMemberAccess: true, cancelled: cancelled) else { return nil }
        return owner
    }

    private func goDeclarationHeader(_ entry: EditorDocumentOutline.Entry, in source: NSString) -> String? {
        guard entry.kind == .function, entry.depth == 0, let opening = entry.parametersOffset else { return nil }
        let end = entry.goTypeParameters?.lowerBound ?? opening
        guard (5...512).contains(end - entry.offset) else { return nil }
        let header = source.substring(with: .init(location: entry.offset, length: end - entry.offset))
        guard header.hasPrefix("func"), header.dropFirst(4).first?.isWhitespace == true else { return nil }
        return header.dropFirst(4).trimmingCharacters(in: .whitespaces)
    }

    private func goMethodBinding(_ entry: EditorDocumentOutline.Entry, in source: NSString) -> (receiver: String?, base: String)? {
        guard let declaration = goDeclarationHeader(entry, in: source), declaration.first == "(",
              let close = declaration.firstIndex(of: ")") else { return nil }
        let name = declaration[declaration.index(after: close)...].trimmingCharacters(in: .whitespaces)
        guard name.utf16.elementsEqual(entry.title.utf16) else { return nil }
        let parts = declaration[declaration.index(after: declaration.startIndex)..<close].split(whereSeparator: \.isWhitespace)
        guard (1...2).contains(parts.count), var base = parts.last else { return nil }
        if base.first == "*" { base = base.dropFirst() }
        let receiver = parts.count == 2 ? String(parts[0]) : nil
        guard EditorDocumentOutline.isIdentifier(String(base), language: .go),
              receiver.map({ EditorDocumentOutline.isIdentifier($0, language: .go) }) != false else { return nil }
        return (receiver, String(base))
    }

    private func kotlinArgumentTemplate(_ parameters: [String], in group: Group, through end: Int,
                                        entry: EditorDocumentOutline.Entry, source: NSString, directMember: Bool) -> EditorArgumentTemplate? {
        guard directMember || entry.depth == 0 && group.topLevel,
              isPlainKotlinFunction(entry, in: source),
              !tokens.contains(where: { $0.kind == .comment && (group.opening..<end).contains($0.range.location) }) else { return nil }
        return .init(kotlin: parameters, defaulted: group.defaultedParameters)
    }

    private func isPlainKotlinFunction(_ entry: EditorDocumentOutline.Entry, in source: NSString) -> Bool {
        let start = entry.offset + 3
        guard let opening = entry.parametersOffset, (1...512).contains(opening - start) else { return false }
        return source.substring(with: .init(location: start, length: opening - start))
            .trimmingCharacters(in: .whitespaces).utf16.elementsEqual(entry.title.utf16)
    }

    private func kotlinCallIsDirect(_ name: String, call: Group, end: Int, in source: NSString, receiverScope: Range<Int>?) -> Bool {
        guard let identifier = identifierRange(before: call.opening, in: source) else { return false }
        var left = identifier.location
        while left > 0, EditorLexicalCursor.white(source.character(at: left - 1)) { left -= 1 }
        if receiverScope == nil, left > 0 {
            guard ![46, 58, 64].contains(source.character(at: left - 1)),
                  !tokens.contains(where: { $0.kind == .comment && NSLocationInRange(left - 1, $0.range) }) else { return false }
        }
        var right = end + 1
        while right < source.length, EditorLexicalCursor.white(source.character(at: right)) { right += 1 }
        if right < source.length, [47, 123].contains(source.character(at: right)) { return false }
        while right < source.length, EditorLexicalCursor.asciiIdentifierContinuation(source.character(at: right)) { right += 1 }
        if right < source.length, source.character(at: right) == 64 { return false }
        // A recognised same-name value may be callable instead of the declaration.
        for token in tokens where token.kind == .keyword && token.range.length == 3
            && receiverScope?.contains(token.range.location) != false {
            guard ["val", "var"].contains(source.substring(with: token.range)) else { continue }
            var cursor = NSMaxRange(token.range)
            while cursor < source.length, EditorLexicalCursor.horizontal(source.character(at: cursor)) { cursor += 1 }
            let start = cursor
            while cursor < source.length, EditorLexicalCursor.asciiIdentifierContinuation(source.character(at: cursor)) { cursor += 1 }
            if cursor > start,
               source.substring(with: .init(location: start, length: cursor - start)).utf16.elementsEqual(name.utf16) { return false }
        }
        return true
    }

    private func hasConflictingCallBinding(_ name: String, in source: NSString, within scope: Range<Int>, keeping checked: Set<Int>,
                                           argumentEnds: [Int: Int], allowingMemberAccess: Bool = false,
                                           ignoringMemberOccurrences: Bool = true, blockingTokens: [TextSyntaxToken]? = nil,
                                           cancelled: () -> Bool) -> Bool {
        let opaque = (blockingTokens ?? tokens).filter { $0.kind == .comment || $0.kind == .string }
        var start = scope.lowerBound, trivia = 0
        func continuesName(_ unit: UInt16) -> Bool {
            EditorLexicalCursor.asciiIdentifierContinuation(unit) || unit == 36 || unit >= 128
                || language == .r && unit == 46 || language == .julia && unit == 33
        }
        func skipSpace(_ offset: Int) -> Int {
            var cursor = offset
            while cursor < scope.upperBound, EditorLexicalCursor.white(source.character(at: cursor)) { cursor += 1 }
            return cursor
        }
        while start < scope.upperBound {
            if cancelled() { return true }
            let match = source.range(of: name, options: .literal, range: .init(location: start, length: scope.upperBound - start))
            guard match.location != NSNotFound else { break }
            start = NSMaxRange(match)
            guard !checked.contains(match.location),
                  match.location == 0 || !continuesName(source.character(at: match.location - 1)),
                  start == source.length || !continuesName(source.character(at: start)) else { continue }
            while trivia < opaque.count, NSMaxRange(opaque[trivia].range) <= match.location { trivia += 1 }
            if trivia < opaque.count, NSLocationInRange(match.location, opaque[trivia].range) { continue }
            var left = match.location
            while left > 0, EditorLexicalCursor.white(source.character(at: left - 1)) { left -= 1 }
            if ignoringMemberOccurrences, left > 0, source.character(at: left - 1) == 46 { continue }
            if allowingMemberAccess {
                let right = skipSpace(start)
                if right < scope.upperBound, source.character(at: right) == 46 { continue }
            }
            if let end = argumentEnds[skipSpace(start)], end < scope.upperBound,
               !Self.isCFamily(language) || admitsCFamilyCall(at: match.location, in: source) {
                if language == .python || language == .lua { continue }
                let right = skipSpace(end + 1)
                // An ordinary call can end at another argument or statement.
                // A possible local declaration or value defers insertion.
                if right == scope.upperBound || [41, 44, 58, 59, 93].contains(source.character(at: right)) { continue }
            }
            return true
        }
        return false
    }

    private func rustArgumentTemplate(_ parameters: [String], in group: Group, through end: Int,
                                      entry: EditorDocumentOutline.Entry) -> EditorArgumentTemplate? {
        guard outline.scopes.contains(where: { $0.entry.offset == entry.offset && $0.openingOffset.map { $0 > end } == true }),
              !tokens.contains(where: {
                  $0.kind == .comment && (group.opening..<end).contains($0.range.location)
              }) else { return nil }
        return .init(rust: parameters)
    }

    private func scriptArgumentTemplate(_ parameters: [String], in group: Group, through end: Int,
                                        entry: EditorDocumentOutline.Entry, source: NSString, tokens: [TextSyntaxToken],
                                        bodies: Set<Int>, constructor: Bool) -> EditorArgumentTemplate? {
        guard entry.depth == 0, group.topLevel || constructor,
              let opening = EditorJavaScriptStructure.bodyOpening(after: end, in: source, ignoring: tokens),
              bodies.contains(opening),
              !tokens.contains(where: { $0.kind == .comment && (group.opening..<end).contains($0.range.location) })
        else { return nil }
        let formals = if constructor, language == .typescript {
            parameters.map { parameter in
                var spelling = parameter[...]
                while let word = spelling.split(whereSeparator: \.isWhitespace).first,
                      ["public", "protected", "private", "readonly", "override"].contains(word) {
                    spelling = spelling.dropFirst(word.count).drop(while: \.isWhitespace)
                }
                return String(spelling)
            }
        } else { parameters }
        return .init(script: formals, language: language, defaulted: group.defaultedParameters)
    }

    private func isRustModule(_ scope: EditorDocumentOutline.Scope, in source: NSString) -> Bool {
        let start = scope.entry.offset
        return scope.entry.kind == .type && start + 3 < source.length
            && source.substring(with: NSRange(location: start, length: 3)) == "mod"
            && EditorLexicalCursor.white(source.character(at: start + 3))
    }

    private func rustModule(containing offset: Int, in source: NSString) -> Int? {
        outline.scopes.last {
            $0.entry.offset < offset && offset < $0.end && isRustModule($0, in: source)
        }?.entry.offset
    }

    private func identifierRange(before opener: Int, in source: NSString) -> NSRange? {
        if language == .wgsl {
            guard let end = previousCodeEnd(before: opener, in: source) else { return nil }
            var start = end
            while start > 0 {
                let character = source.rangeOfComposedCharacterSequence(at: start - 1)
                guard NSMaxRange(character) == start,
                      source.substring(with: character).unicodeScalars.allSatisfy({
                          EditorDocumentOutline.isIdentifierContinuation($0, language: .wgsl)
                      }) else { break }
                guard end - character.location <= 180 else { return nil }
                start = character.location
            }
            let range = NSRange(location: start, length: end - start)
            guard EditorDocumentOutline.isIdentifier(source.substring(with: range), language: .wgsl) else { return nil }
            return range
        }
        var end = opener
        while end > 0, [.php, .java, .csharp, .dart].contains(language) ? EditorLexicalCursor.white(source.character(at: end - 1))
                                                            : EditorLexicalCursor.horizontal(source.character(at: end - 1)) { end -= 1 }
        var start = end
        while start > 0, EditorLexicalCursor.asciiIdentifierContinuation(source.character(at: start - 1))
            || language == .dart && source.character(at: start - 1) == 36 { start -= 1 }
        guard (1...180).contains(end - start), EditorLexicalCursor.asciiIdentifierStart(source.character(at: start))
                || language == .dart && source.character(at: start) == 36,
              start == 0 || source.character(at: start - 1) < 128 else { return nil }
        return .init(location: start, length: end - start)
    }

    private func memberCallName(before opener: Int, in source: NSString) -> (name: String, offset: Int, explicit: Bool)? {
        guard let name = identifierRange(before: opener, in: source) else { return nil }
        func beforeSpace(_ stop: Int) -> Int? {
            var offset = stop
            while offset > 0, EditorLexicalCursor.white(source.character(at: offset - 1)) { offset -= 1 }
            if offset > 0, tokens.contains(where: { $0.kind == .comment && NSLocationInRange(offset - 1, $0.range) }) { return nil }
            return offset
        }
        var beginning = name.location
        guard let separator = beforeSpace(beginning) else { return nil }
        if separator > 0, source.character(at: separator - 1) == 46 {
            guard let receiver = identifierRange(before: separator - 1, in: source), source.substring(with: receiver) == "this"
            else { return nil }
            beginning = receiver.location
        }
        guard let previous = beforeSpace(beginning) else { return nil }
        if previous > 0, [36, 46, 58, 62, 64, 92].contains(source.character(at: previous - 1)) { return nil }
        if identifierRange(before: previous, in: source).map({ source.substring(with: $0) }) == "new" { return nil }
        return (source.substring(with: name), name.location, beginning != name.location)
    }

    private func cSharpConstructedName(before opener: Int, in source: NSString) -> NSRange? {
        guard let name = identifierRange(before: opener, in: source),
              let keyword = identifierRange(before: name.location, in: source),
              source.substring(with: keyword) == "new", NSMaxRange(keyword) < name.location,
              keyword.location == 0 || ![46, 58, 64].contains(source.character(at: keyword.location - 1)),
              !tokens.contains(where: {
                  ($0.kind == .comment || $0.kind == .string) && NSLocationInRange(keyword.location, $0.range)
              }) else { return nil }
        return name
    }

    private func name(before opener: Int, in source: NSString) -> String? {
        guard let identifier = identifierRange(before: opener, in: source) else { return nil }
        var previous = identifier.location
        while previous > 0, EditorLexicalCursor.horizontal(source.character(at: previous - 1)) { previous -= 1 }
        if language == .wgsl || language == .ruby {
            guard let end = previousCodeEnd(before: identifier.location, in: source),
                  end == 0 || ![46, 58, 64].contains(source.character(at: end - 1)) else { return nil }
            previous = end
        }
        if language == .dart {
            while previous > 0, EditorLexicalCursor.white(source.character(at: previous - 1)) { previous -= 1 }
            if previous > 0, source.character(at: previous - 1) == 64
                || tokens.contains(where: { $0.kind == .comment && NSLocationInRange(previous - 1, $0.range) }) { return nil }
        }
        if language == .lua, !isDirectLuaName(at: identifier.location, in: source) { return nil }
        if previous > 0, [35, 36, 46, 96].contains(source.character(at: previous - 1)) { return nil }
        if previous >= 2 {
            let left = source.character(at: previous - 2), right = source.character(at: previous - 1)
            if (language == .rust || Self.isCFamily(language)) && left == 58 && right == 58 { return nil }
            if Self.isCFamily(language) && left == 45 && right == 62 { return nil }
        }
        if language == .php, !isDirectPHPName(at: identifier.location, in: source) { return nil }
        return source.substring(with: identifier)
    }

    private func isDirectLuaName(at start: Int, in source: NSString) -> Bool {
        let lower = max(0, start - 512)
        var previous = start
        while previous > lower {
            if EditorLexicalCursor.white(source.character(at: previous - 1)) { previous -= 1 }
            else if let comment = tokens.last(where: { $0.kind == .comment && NSMaxRange($0.range) == previous }) {
                guard comment.range.location >= lower else { return false }
                previous = comment.range.location
            } else { break }
        }
        return previous == 0 || previous > lower && ![46, 58].contains(source.character(at: previous - 1))
    }

    private func allowsPHPCall(in source: NSString, cancelled: () -> Bool) -> Bool {
        var insidePHP = false
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 256), cancelled() { return false }
            if token.kind == .keyword,
               ["namespace", "use"].contains(source.substring(with: token.range).lowercased()) { return false }
            guard token.range.location < caret else { continue }
            if token.kind == .comment && caret < NSMaxRange(token.range) { return false }
            if token.kind == .punctuation, token.range.length > 1 {
                guard NSMaxRange(token.range) <= caret else { return false }
                insidePHP = token.range.length > 2
            }
        }
        return insidePHP
    }

    private func isDirectPHPName(at start: Int, in source: NSString) -> Bool {
        var previous = start
        let lower = max(0, start - 512)
        while previous > lower {
            if EditorLexicalCursor.white(source.character(at: previous - 1)) {
                previous -= 1
            } else if let comment = tokens.last(where: { $0.kind == .comment && NSMaxRange($0.range) == previous }) {
                guard comment.range.location >= lower else { return false }
                previous = comment.range.location
            } else { break }
        }
        guard previous > lower || lower == 0 else { return false }
        if previous > 0, [36, 46, 92].contains(source.character(at: previous - 1)) { return false }
        if previous >= 2 {
            let pair = source.substring(with: .init(location: previous - 2, length: 2))
            if pair == "::" || pair == "->" { return false }
        }
        if let prior = tokens.last(where: { $0.kind == .keyword && NSMaxRange($0.range) == previous }) {
            return source.substring(with: prior.range).lowercased() != "new"
        }
        return true
    }

    private static func phpParameter(in parameters: [String], arguments: [String], position: Int?) -> String? {
        guard let position, position > 0 else { return nil }
        func label(_ argument: String) -> String? {
            guard let separator = argument.firstIndex(of: ":") else { return nil }
            return Self.label(argument[..<separator], maximumWords: 1)
        }
        if let named = arguments.last.flatMap(label) {
            let matching = parameters.filter { parameter in
                let declaration = parameter.prefix { $0 != "=" }
                guard let sigil = declaration.lastIndex(of: "$") else { return false }
                return Self.label(declaration[declaration.index(after: sigil)...], maximumWords: 1) == named
            }
            return matching.count == 1 ? matching[0] : nil
        }
        guard arguments.dropLast().allSatisfy({ label($0) == nil }) else { return nil }
        if parameters.indices.contains(position - 1) { return parameters[position - 1] }
        return parameters.last.flatMap { $0.range(of: #"\.\.\.\s*\$"#, options: .regularExpression) == nil ? nil : $0 }
    }

    private func argumentLabel(_ text: String) -> String? {
        guard language != .go, language != .rust, !Self.isCFamily(language) else { return nil }
        let separator: Character = [.swift, .dart, .csharp].contains(language) ? ":" : "="
        guard let index = text.firstIndex(of: separator),
              separator != "=" || text.index(after: index) == text.endIndex || text[text.index(after: index)] != "=" else { return nil }
        if language == .dart {
            let name = text[..<index].trimmingCharacters(in: .whitespacesAndNewlines)
            return EditorDocumentOutline.isIdentifier(name, language: .dart) ? name : nil
        }
        if language == .csharp { return EditorCSharpOutline.argumentLabel(in: text[..<index]) }
        return Self.label(text[..<index], maximumWords: 1)
    }

    private static func cSharpParameter(in parameters: [String], position: Int?, label: String?, priorLabels: [String?]) -> String? {
        let binding = parameters.map(EditorCSharpOutline.argumentBinding)
        func name(at index: Int) -> String? {
            guard binding.indices.contains(index), let spelling = binding[index]?.name else { return nil }
            return spelling.hasPrefix("@") ? String(spelling.dropFirst()) : spelling
        }
        if let label {
            let matches = parameters.indices.filter { name(at: $0)?.utf16.elementsEqual(label.utf16) == true }
            return matches.count == 1 ? parameters[matches[0]] : nil
        }
        guard let position, position > 0, priorLabels.enumerated().allSatisfy({ index, label in
            guard let label else { return true }
            return name(at: index)?.utf16.elementsEqual(label.utf16) == true
        }) else { return nil }
        if parameters.indices.contains(position - 1) { return parameters[position - 1] }
        return binding.last.flatMap { $0?.variadic == true ? parameters.last : nil }
    }

    private static func goParameter(in parameters: [String], arguments: [String], position: Int?) -> String? {
        guard let position, position > 0, let last = parameters.last else { return nil }
        let words = last.split(whereSeparator: \.isWhitespace)
        let variadic = words.prefix(2).contains { $0.hasPrefix("...") }
        if let expanded = arguments.firstIndex(where: { $0.hasSuffix("...") }) {
            guard variadic, expanded == arguments.count - 1, expanded == parameters.count - 1 else { return nil }
        }
        if parameters.indices.contains(position - 1) { return parameters[position - 1] }
        return variadic ? last : nil
    }

    private static func scriptParameter(in parameters: [String], position: Int?, typed: Bool) -> String? {
        guard let position, position > 0, let first = parameters.first else { return nil }
        let typeThis = typed && first.split(separator: ":", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines) == "this"
        if typed, first.hasPrefix("//") || first.hasPrefix("/*") { return nil }
        let slots = typeThis ? parameters.dropFirst() : parameters[...]
        let index = slots.startIndex + position - 1
        if slots.indices.contains(index) { return slots[index] }
        return slots.last.flatMap { $0.hasPrefix("...") ? $0 : nil }
    }

    private func parameterLabel(_ text: String) -> String? {
        let index = text.firstIndex { $0 == ":" || language == .python && $0 == "=" } ?? text.endIndex
        if language != .python, index == text.endIndex { return nil }
        return Self.label(text[..<index], maximumWords: language == .python ? 1 : 2, last: language == .kotlin)
    }

    private static func label(_ prefix: Substring, maximumWords: Int, last: Bool = false) -> String? {
        let words = prefix.split(whereSeparator: \.isWhitespace)
        guard (1...maximumWords).contains(words.count), words.allSatisfy({ word in
            word.utf16.first.map(EditorLexicalCursor.asciiIdentifierStart) == true
                && word.utf16.allSatisfy(EditorLexicalCursor.asciiIdentifierContinuation)
        }) else { return nil }
        return (last ? words.last : words.first).map(String.init)
    }

    private static func oneLine(_ value: String) -> String {
        value.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
    }
}
