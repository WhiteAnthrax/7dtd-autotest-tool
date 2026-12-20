#if TESTPILOT_ENABLED
using System;
using System.Collections.Generic;
using HarmonyLib;

namespace SdtdTestPilot;

// Makes the world claim that no area has finished loading, until told to stop.
//
// The mod under test refuses a trip, uncharged, when the destination is not loaded within its
// time limit. Nothing a script can do from outside produces that reliably: any place in the
// world loads in a second or two, a place outside it is moved to the edge, and freezing the
// server long enough makes the client time out first. So the answer itself is held back.
//
// Run it in the process that owns the world. The patch is only installed on first use, so a
// run that never asks for this is not running with World patched.
internal static class ChunkLoadFault
{
    private static bool patched;
    private static bool holding;

    public static void Execute(List<string> args)
    {
        string action = args.Count > 1 ? args[1].ToLowerInvariant() : string.Empty;
        switch (action)
        {
            case "hold":
                if (!EnsurePatched(out string failure))
                {
                    EmitResult("chunks.hold", false, failure);
                    return;
                }

                holding = true;
                EmitResult("chunks.hold", true, "every area now reports as not loaded");
                break;
            case "release":
                holding = false;
                EmitResult("chunks.release", true, "areas report their real state");
                break;
            default:
                Output("[testpilot] usage: testpilot chunks <hold|release>");
                break;
        }
    }

    private static bool EnsurePatched(out string failure)
    {
        failure = string.Empty;
        if (patched)
        {
            return true;
        }

        // The overload the others go through, and the one long enough not to be inlined.
        var target = AccessTools.Method(
            typeof(World), nameof(World.IsChunkAreaLoaded), new[] { typeof(int), typeof(int), typeof(int) });
        if (target == null)
        {
            failure = "World.IsChunkAreaLoaded(int, int, int) not found in this game version";
            return false;
        }

        try
        {
            new Harmony("sdtdtestpilot.chunkloadfault").Patch(
                target, prefix: new HarmonyMethod(typeof(ChunkLoadFault), nameof(Prefix)));
            patched = true;
            return true;
        }
        catch (Exception ex)
        {
            failure = ex.GetType().Name + ": " + ex.Message;
            return false;
        }
    }

    private static bool Prefix(ref bool __result)
    {
        if (!holding)
        {
            return true;
        }

        __result = false;
        return false;
    }

    private static void EmitResult(string action, bool ok, string detail)
    {
        Output($"TESTPILOT_RESULT {{\"action\":\"{action}\",\"ok\":{(ok ? "true" : "false")},\"detail\":\"{Escape(detail)}\"}}");
    }

    private static string Escape(string value)
    {
        return (value ?? string.Empty).Replace("\\", "\\\\").Replace("\"", "\\\"");
    }

    private static void Output(string message)
    {
        Log.Info(message);
        SdtdConsole.Instance.Output(message);
    }
}
#endif
