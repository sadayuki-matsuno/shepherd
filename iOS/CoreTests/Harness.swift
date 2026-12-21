import Foundation

// The same minimal harness as the Mac suite's Tests/Harness.swift (no XCTest in the CLT).
var testFailures = 0
var testAssertions = 0
private var currentTest = ""

func test(_ name: String, _ body: () -> Void) {
    currentTest = name
    body()
}

func expect(_ cond: Bool, _ what: String, file: String = #file, line: Int = #line) {
    testAssertions += 1
    if !cond {
        testFailures += 1
        print("FAIL [\(currentTest)] \(what)  (\((file as NSString).lastPathComponent):\(line))")
    }
}

func expectEq<T: Equatable>(_ got: T, _ want: T, _ what: String = "", file: String = #file, line: Int = #line) {
    testAssertions += 1
    if got != want {
        testFailures += 1
        print("FAIL [\(currentTest)] \(what): got \(got), want \(want)  (\((file as NSString).lastPathComponent):\(line))")
    }
}

func fixture(_ name: String) -> String {
    let dir = ((#filePath as NSString).deletingLastPathComponent as NSString).appendingPathComponent("fixtures")
    return (try? String(contentsOfFile: (dir as NSString).appendingPathComponent(name), encoding: .utf8)) ?? ""
}
