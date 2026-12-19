import Foundation

// Native oracle for rust/crates/integrations/tests/foundation_input.rs: reads each input with the
// real `JSONSerialization` and prints its verdict. Stdin: name TAB hex bytes, one input per line.
// Stdout: name TAB hex TAB OK or ERR (tests/run-rmparity-tests.sh compares it with native.tsv).
func unhex(_ s: Substring) -> Data {
    var data = Data()
    var i = s.startIndex
    while i < s.endIndex {
        let j = s.index(i, offsetBy: 2)
        data.append(UInt8(s[i..<j], radix: 16)!)
        i = j
    }
    return data
}

while let line = readLine() {
    let f = line.split(separator: "\t", omittingEmptySubsequences: false)
    guard f.count == 2 else { exit(2) }
    let ok = (try? JSONSerialization.jsonObject(with: unhex(f[1]))) != nil
    print("\(f[0])\t\(f[1])\t\(ok ? "OK" : "ERR")")
}
