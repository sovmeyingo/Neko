# Official 1.4.8 Neko candidate

`neko.patch` rebases the official `OpenSteam001/OpenSteamTool` 1.4.8
sources into a `Neko.dll` build. Both loader DLLs load that filename.
`publish-neko.ps1` polls the official latest release and builds the Neko
package. If the patch no longer applies to a future release, publication
stops before changing the live update pointer.

The local dry run built the release package from a fresh clone and checked
the PE format, DLL names, update identity, embedded version and SHA-256.
The preview package is in the local `Neko-official-1.4.8-aday` folder.

This branch is a candidate. The previous Neko fork contains custom modules
not present in official 1.4.8, including Tokeer, ManifestDonor and ProxyHeal.
Before moving this workflow to the default branch and publishing to the
`updates` feed, those functions need parity review and live Steam testing.
