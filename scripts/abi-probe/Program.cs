using System;
using System.Globalization;
using System.IO;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Threading;

// ============================================================================
// ABI 校准探针 —— 在「目标镜像 × binfmt 模拟器 × SDK 的 ABI」这个矩阵里跑同一套程序，
// 用来判定某个组合能不能真的跑 .NET，而不是只看 `dotnet --info` 是不是回了个版本号。
//
// 每个模式都跑在独立进程里（崩溃类模式不能让别的模式背锅），退出码即结论：
//   hello         0    托管层起来了、RID/架构/框架版本对得上
//   float         0    浮点/向量结果确定，跨模拟器应与真机逐位一致（抓静默的模拟错误）
//   nre           0    异常能抛出也能被捕获（栈展开、展开时的 GC 协作）
//   nre-unhandled 134  未捕获异常 → 运行时的 abort 路径（SIGABRT，不是让 qemu 直接崩）
//   so            134  栈溢出探测（栈保护页 + 运行时自己的处理路径）
//   threads       0    多线程 + Interlocked（原子指令、futex、GC 的挂起/恢复）
//   io            0    文件系统调用
//
// 「rc=134 且输出里有运行时的错误文本」才是通过；qemu 自己 `uncaught target signal 6`
// 而无运行时的栈回溯，说明是模拟器/ABI 层出错，不是被测的这条路径。
// ============================================================================
internal static class Probe
{
    private static int Main(string[] args)
    {
        string mode = args.Length > 0 ? args[0] : "hello";
        CultureInfo inv = CultureInfo.InvariantCulture;
        switch (mode)
        {
            case "hello":
                Console.WriteLine("HELLO");
                Console.WriteLine($"rid={RuntimeInformation.RuntimeIdentifier} arch={RuntimeInformation.ProcessArchitecture} bits={IntPtr.Size * 8}");
                Console.WriteLine($"framework={RuntimeInformation.FrameworkDescription} version={Environment.Version}");
                Console.WriteLine($"os={RuntimeInformation.OSDescription}");
                return 0;

            case "float":
                // 全部走确定性的算术，结果用 "R" 往返格式打印：任何一位不一样都说明
                // 模拟器把指令模拟错了（FPU/向量寄存器、舍入模式、NaN 处理）。
                double s = 0;
                for (int i = 1; i <= 100000; i++) s += Math.Sqrt(i) * 1.0000001;
                float f = 1.0f;
                for (int i = 1; i <= 1000; i++) f = f * 1.0000001f + 0.5f;
                var v = new double[256];
                for (int i = 0; i < v.Length; i++) v[i] = i * 0.5;
                double t = 0;
                foreach (double x in v) t += x * x;
                Console.WriteLine($"DOUBLE={s.ToString("R", inv)}");
                Console.WriteLine($"FLOAT={f.ToString("R", inv)}");
                Console.WriteLine($"VEC={t.ToString("R", inv)}");
                return 0;

            case "nre":
                try
                {
                    object? o = null;
                    Console.WriteLine(o!.GetHashCode());
                    Console.WriteLine("NO_EXCEPTION");
                    return 3;
                }
                catch (NullReferenceException)
                {
                    Console.WriteLine("NRE_CAUGHT");
                    return 0;
                }

            case "nre-unhandled":
                Console.WriteLine("NRE_UNHANDLED_BEGIN");
                object? p = null;
                Console.WriteLine(p!.GetHashCode());
                return 4;

            case "so":
                Console.WriteLine("SO_BEGIN");
                Recurse(0);
                return 5;

            case "threads":
                const int n = 8, iters = 20000;
                var threads = new Thread[n];
                int total = 0;
                for (int i = 0; i < n; i++)
                {
                    threads[i] = new Thread(() =>
                    {
                        for (int j = 0; j < iters; j++) Interlocked.Increment(ref total);
                    });
                    threads[i].Start();
                }
                foreach (Thread th in threads) th.Join();
                Console.WriteLine($"THREADS={total}");
                GC.Collect();
                Console.WriteLine($"GC_OK={GC.GetTotalMemory(false) > 0}");
                return total == n * iters ? 0 : 6;

            case "io":
                string tmp = Path.Combine(Path.GetTempPath(), "probe-io.txt");
                File.WriteAllText(tmp, "abcdef");
                Console.WriteLine($"IO={File.ReadAllText(tmp)}");
                File.Delete(tmp);
                return 0;
        }
        Console.Error.WriteLine($"未知模式: {mode}");
        return 2;
    }

    // NoInlining 是必须的：否则 Release 下会被优化成尾递归/循环，栈溢出模式就永远不触发了
    [MethodImpl(MethodImplOptions.NoInlining)]
    private static int Recurse(int d) => Recurse(d + 1) + 1;
}
