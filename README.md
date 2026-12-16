# FixVScriptArrayNetProps

Restores VScript `NetProps` access to array send props (`m_hMyWeapons`, `m_iAmmo`, ...) on
Counter-Strike: Source build 11345315 (2026-12-15) and newer, Linux servers (x86_64 and i386).

## The problem

The CS:S update of 2026-12-15 (build 11345315, synced with TF2) changed `CNetPropManager`, the code
behind the VScript `NetProps` functions. Every lookup now goes through `IsSendPropDirectlyAddressable()`,
which refuses any `SendProp` whose `m_pExtraData` is not `NULL`.

`SendProp::SendProp()` never initialises `m_pExtraData`, and `SendPropArray3()` copies its `SendProp`
argument (built on the stack) into every element prop of the array. The element props of every
`SendPropArray3` therefore carry a stale stack value in `m_pExtraData` (on our servers, the address of
`__dso_handle`, left on the stack by the `__cxa_atexit` calls of the send table initialisers). Before the
update nothing read it; now `NetProps` refuses those props:

```squirrel
NetProps.GetPropArraySize(player, "m_hMyWeapons")      // -1 (48 expected)
NetProps.GetPropEntityArray(player, "m_hMyWeapons", 0) // null (weapon_knife expected)
NetProps.GetPropIntArray(player, "m_iAmmo", 6)         // -1
```

Map scripts that read the weapons or the ammo of a player through `NetProps` stopped working. The
`DataMap.` prefix (`"DataMap.m_hMyWeapons"`) still works, and SourceMod (`GetEntProp`, `Prop_Send` and
`Prop_Data`) is not affected. Valve issue:
[ValveSoftware/Source-1-Games#8554](https://github.com/ValveSoftware/Source-1-Games/issues/8554).

## The fix

When it loads, the plugin walks the send table of every server class (from `g_pServerClassHead`),
recursively, and sets `m_pExtraData` back to `NULL` on:

- the element props of `SendPropArray3` tables (the parent `DataTable` prop has an `m_pArrayProp`),
- `DPT_Array` props and their element templates (`SPROP_INSIDEARRAY`),

unless the prop belongs to a `SendPropUtlVector`. `SendPropUtlVector` is the only code that sets a real
`m_pExtraData` (a `CSendPropExtra_UtlVector`). Its props are recognised by their proxies
(`SendProxy_UtlVectorElement`, `SendProxy_UtlVectorElement_DataTable`, `SendProxy_UtlVectorLength`,
`SendProxy_LengthTable`) and are never touched.

Nothing else reads `SendProp::m_pExtraData`: in `server_srv.so` and `engine_srv.so` the only readers are
those four proxies and `IsSendPropDirectlyAddressable()`. The value is not part of the send table data
sent to the clients nor of the send table CRC, so networking does not change.

`CNetPropManager` caches successful lookups only (a refused prop is looked up again on the next call), so
the plugin works as soon as it is loaded, also in the middle of a map. Loading it again finds nothing left
to clear.

The plugin logs once, at load, the number of props cleared per table:

```
[FixVScriptArrayNetProps.smx] Cleared 48/48 props in table m_hMyWeapons
[FixVScriptArrayNetProps.smx] Scanned ... server classes, ... send tables, ... props: cleared a stale m_pExtraData on ... array props in ... tables, kept ... real ones (SendPropUtlVector), left 0 unexpected ones untouched.
```

## When to remove it

Remove the plugin once Valve fixes the issue (initialises `SendProp::m_pExtraData` or relaxes the check
in `IsSendPropDirectlyAddressable`). The plugin then reports `cleared ... on 0 array props`.

## Requirements

- Counter-Strike: Source build 11345315 or newer
- Linux server: x86_64 (`srcds_run_64`, `linux64` keys, tested) or i386 (`srcds_run`, `linux` keys,
  measured on the 32-bit binaries of the same build but not tested on a server). Windows and macOS are not
  supported (no keys).
- SourceMod 1.13 (virtual addresses, `LoadAddressFromAddress`)
