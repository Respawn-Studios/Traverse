import XCTest
@testable import ExplorerCore

final class SourceImportExtractorTests: XCTestCase {
    func testExtractsSwiftImportsWithAttributesAndIgnoresComments() {
        let source = """
        // import IgnoredComment
        import Foundation
        @testable import ExplorerCore
        @_spi(ApplicationOwnership) import FileOperations
        /* import InBlockComment */
        public import struct Darwin.C.stat
        """
        let imports = SourceImportExtractor.extract(from: source, language: .swift)
        XCTAssertEqual(imports.map(\.module), ["Foundation", "ExplorerCore", "FileOperations", "Darwin.C.stat"])
        XCTAssertEqual(imports.map(\.line), [2, 3, 4, 6])
        let ns = source as NSString
        for item in imports {
            XCTAssertTrue(ns.substring(from: item.utf16Offset).hasPrefix(item.rawStatement))
        }
    }

    func testExtractsPythonImportsAndFromStatements() {
        let source = """
        # import ignored
        import os, sys as system
        from pathlib import Path
        from .local.utils import helper
        """
        let imports = SourceImportExtractor.extract(from: source, language: .python)
        XCTAssertEqual(imports.map(\.module), ["os", "sys", "pathlib", ".local.utils"])
        XCTAssertEqual(imports.map(\.line), [2, 2, 3, 4])
    }

    func testExtractsJavaScriptAndTypeScriptImportsAndRequires() {
        let source = """
        import React, { useState } from 'react';
        import "./styles.css";
        export { Button } from "./Button";
        const fs = require("node:fs");
        // import fake from "fake";
        """
        let imports = SourceImportExtractor.extract(from: source, language: .typescript)
        XCTAssertEqual(imports.map(\.module), ["react", "./styles.css", "./Button", "node:fs"])
        XCTAssertEqual(imports.map(\.line), [1, 2, 3, 4])
    }

    func testExtractsRustUseAndExternCrate() {
        let source = """
        use std::collections::HashMap;
        pub use crate::error::Error;
        pub(crate) use super::config;
        extern crate serde;
        """
        let imports = SourceImportExtractor.extract(from: source, language: .rust)
        XCTAssertEqual(imports.map(\.module), [
            "std::collections::HashMap",
            "crate::error::Error",
            "super::config",
            "serde"
        ])
        XCTAssertEqual(imports.map(\.line), [1, 2, 3, 4])
    }

    func testExtractsGoSingleAndGroupedImports() {
        let source = """
        package main

        import "fmt"
        import (
            "os"
            httpalias "net/http"
            // "ignored/pkg"
        )
        """
        let imports = SourceImportExtractor.extract(from: source, language: .go)
        XCTAssertEqual(imports.map(\.module), ["fmt", "os", "net/http"])
        XCTAssertEqual(imports.map(\.line), [3, 5, 6])
    }

    func testExtractsCFamilyIncludes() {
        let source = """
        #include <stdio.h>
          #include "local/header.h"
        #import <Foundation/Foundation.h>
        // #include <ignored.h>
        """
        let imports = SourceImportExtractor.extract(from: source, language: .cFamily)
        XCTAssertEqual(imports.map(\.module), ["stdio.h", "local/header.h", "Foundation/Foundation.h"])
        XCTAssertEqual(imports.map(\.line), [1, 2, 3])
    }

    func testRespectsMaximumItemsBound() {
        let source = (1...300).map { "import Mod\($0)" }.joined(separator: "\n")
        let imports = SourceImportExtractor.extract(from: source, language: .swift)
        XCTAssertEqual(imports.count, SourceImportExtractor.maximumItems)
        XCTAssertEqual(imports.first?.module, "Mod1")
        XCTAssertEqual(imports.last?.module, "Mod\(SourceImportExtractor.maximumItems)")
    }
}
