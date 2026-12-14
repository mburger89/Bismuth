import Foundation
import MLX

/// `bismuth-engine-mlx --self-test`: proves the helper can reach its metallib by running one tiny op on the GPU.
public enum MLXSelfTest {
    /// Evaluates (MLXArray([1, 2, 3]) * 2).sum() on the GPU; true when it is 12. Prints "bismuth-engine-mlx: self-test ok" on success.
    public static func run() -> Bool {
        let total = (MLXArray([1, 2, 3] as [Int32]) * 2).sum()
        eval(total)
        guard total.item(Int32.self) == 12 else {
            FileHandle.standardError.write(Data("bismuth-engine-mlx: self-test failed\n".utf8))
            return false
        }
        print("bismuth-engine-mlx: self-test ok")
        return true
    }
}
