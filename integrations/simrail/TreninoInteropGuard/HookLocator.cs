using System.Collections.Generic;
using System.Linq;
using System.Reflection;

namespace TreninoInteropGuard;

/// <summary>
/// Finds Il2CppInterop's Class_GetFieldDefaultValue_Hook.FindTargetMethod without enumerating types.
///
/// The guard runs before MelonLoader regenerates Il2CppAssemblies after a game update. Enumerating
/// Il2CppInterop.Runtime's types (as Harmony's AccessTools.TypeByName does) loads Il2Cppmscorlib.dll
/// from there and locks it; the generator then cannot delete it and MelonLoader aborts the game.
/// </summary>
internal static class HookLocator
{
    public const string RuntimeAssembly = "Il2CppInterop.Runtime";
    public const string HookType = "Il2CppInterop.Runtime.Injection.Hooks.Class_GetFieldDefaultValue_Hook";

    public static MethodInfo? FindTargetMethod(IEnumerable<Assembly> assemblies) =>
        assemblies.FirstOrDefault(a => a.GetName().Name == RuntimeAssembly)
            ?.GetType(HookType, throwOnError: false)
            ?.GetMethod("FindTargetMethod");
}
