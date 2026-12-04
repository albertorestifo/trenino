using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Reflection.Emit;
using System.Runtime.Loader;
using Xunit;

namespace TreninoInteropGuard.Tests;

/// <summary>
/// The guard runs before MelonLoader regenerates Il2CppAssemblies after a SimRail update. Loading
/// anything from there (Il2CppInterop.Runtime references Il2Cppmscorlib) locks the old file, the
/// generator cannot delete it, and MelonLoader aborts the game on start (2026-12-04).
/// </summary>
public class HookLocatorTests
{
    private static string? Net6Dir()
    {
        var dir = typeof(HookLocatorTests).Assembly.GetCustomAttribute<SimRailDirAttribute>()?.Path;
        var net6 = dir == null ? null : Path.Combine(dir, "MelonLoader", "net6");
        return net6 != null && File.Exists(Path.Combine(net6, "Il2CppInterop.Runtime.dll")) ? net6 : null;
    }

    [Fact]
    public void FindsTheHookWithoutLoadingIl2CppAssemblies()
    {
        var net6 = Net6Dir();
        Assert.SkipWhen(net6 == null, "SimRail with MelonLoader is not installed");


        var context = new AssemblyLoadContext("il2cppinterop");
        var requested = new List<string>();
        context.Resolving += (ctx, name) =>
        {
            requested.Add(name.Name!);
            var path = Path.Combine(net6!, name.Name + ".dll");
            return File.Exists(path) ? ctx.LoadFromAssemblyPath(path) : null;
        };
        var runtime = context.LoadFromAssemblyPath(Path.Combine(net6!, "Il2CppInterop.Runtime.dll"));

        var target = HookLocator.FindTargetMethod(new[] { runtime });

        Assert.NotNull(target);
        Assert.Equal("FindTargetMethod", target!.Name);

        // Harmony's patch copies FindTargetMethod's IL and resolves everything it references. (Harmony itself
        // cannot run here: MelonLoader's MonoMod hangs on .NET 9.)
        foreach (var token in MemberTokens(target)) target.Module.ResolveMember(token);

        Assert.DoesNotContain(requested, n => n.StartsWith("Il2Cpp", StringComparison.Ordinal) && n != "Il2CppInterop.Common");
    }

    private static readonly Dictionary<short, OpCode> OpCodesByValue = typeof(OpCodes)
        .GetFields(BindingFlags.Public | BindingFlags.Static)
        .Select(f => (OpCode)f.GetValue(null)!)
        .ToDictionary(o => o.Value);

    /// <summary>The method, field and type tokens in a method body's IL.</summary>
    private static IEnumerable<int> MemberTokens(MethodInfo method)
    {
        var il = method.GetMethodBody()!.GetILAsByteArray()!;
        for (var i = 0; i < il.Length;)
        {
            var op = OpCodesByValue[il[i] == 0xFE ? (short)(0xFE00 | il[i + 1]) : il[i]];
            i += op.Size;
            switch (op.OperandType)
            {
                case OperandType.InlineMethod or OperandType.InlineField or OperandType.InlineType or OperandType.InlineTok:
                    yield return BitConverter.ToInt32(il, i);
                    i += 4;
                    break;
                case OperandType.InlineSwitch:
                    i += 4 + 4 * BitConverter.ToInt32(il, i);
                    break;
                case OperandType.InlineNone: break;
                case OperandType.ShortInlineBrTarget or OperandType.ShortInlineI or OperandType.ShortInlineVar: i += 1; break;
                case OperandType.InlineVar: i += 2; break;
                case OperandType.InlineI8 or OperandType.InlineR: i += 8; break;
                default: i += 4; break;
            }
        }
    }

    [Fact]
    public void ReturnsNullWithoutIl2CppInterop()
    {
        Assert.Null(HookLocator.FindTargetMethod(new[] { typeof(HookLocatorTests).Assembly }));
    }
}
