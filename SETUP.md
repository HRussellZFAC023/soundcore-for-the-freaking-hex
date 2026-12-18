# Setup and recovery

Run commands from the repository root. Start with a blank text editor. Verify that Hex alone records, finishes and pastes on each machine before adding a bridge. Use F18 as the dictation shortcut on the Mac. A MacBook keyboard may need a mapped key.

## 1. Cleanup only

1. Run `hex commands init` only for a new workspace. Inspect `~/.config/hex` on either computer. If a config exists, back it up outside the checkout. Hex loads a single config.
2. For a fresh starter, replace its contents with [hex.config.js](hex/hex.config.js). If you have customizations, merge the tidy function and clear-dictation entry instead. Keep the original filename. Run `hex commands check`.
3. In Hex Output, add **Clear dictation** as a final transformation in Global or your preferred mode. Keep other mode fields intact. Try polished style, filler removal and spoken formatting. Apple Intelligence is optional on supported Macs. Check a short and a long sample separately.
4. Try “Tasks. One, fix audio. Two, test the Mac. Three, test Windows.” Expect separate numbered lines when the input includes the markers and punctuation. The transform skips several kinds of structured text and terminal input. It is a heuristic.

No Node installation is needed by Hex. Developers can run `node tests/cleanup.mjs`. See the [Hex transform contract](https://anoma.ly/hex/docs/transforms).

### Optional Mac paragraph experiment

[Refine.swift](mac/Refine.swift) uses Apple's [Foundation Models](https://developer.apple.com/documentation/foundationmodels) on macOS 26+ with Apple Intelligence available. Build with `swiftc -parse-as-library -O mac/Refine.swift -o refine` using a compatible SDK and deployment target. Pipe a synthetic single paragraph into `./refine`. The model chooses sentence indices, never the output words. The program returns the original on errors. It is separate from Hex's built-in timeout and disabled by default.

For the opt-in integration run `sh mac/prepare.sh` from the checkout. It prints a private staging directory. Review the generated hex.config.js and soundcore-paragraphs binary alongside the source. Back up the existing Hex config first. For a workspace using only this project's transform, copy soundcore-paragraphs into ~/.config/hex and replace the contents of the existing Hex config with the generated script. Keep one config file. For custom setups merge the extra function and imports manually. Run `hex commands check` and review the local process request under Output. Look for **Your transformations want to run programs** at the top of Output. The only program listed should be **soundcore-paragraphs**, with no network access. Only approve a configuration you have verified. Re-check permissions after edits.

The extra pass handles eligible single-paragraph English prose of 340 to 5000 characters with 4 to 55 sentences. It sends text on standard input to a local helper. The model proposes paragraph boundaries. The transform reconstructs text only from existing sentences and rejects changes beyond paragraph breaks. The helper has five seconds, so eligible long clips can take additional time after the built-in pass. No speech or typed text is sent over the internet by these scripts. The optional Windows bridge transports audio separately.

Run `node tests/paragraphs.mjs` for refusal, output integrity and context checks. To undo, restore the backed-up config, check it with Hex, then remove only the soundcore-paragraphs helper. The base transform works without process access.

## 2. Mac bridge

Requires a paired soundcore Work named exactly `soundcore Work`, Hex in `~/Applications/Hex.app`, and Apple command line development tools. Confirm the Work Bluetooth address in System Information. Keep competing pendant control apps closed during setup.

```sh
sh mac/test.sh
# Replace the synthetic address locally. Do not commit device values.
export SOUNDCORE_ADDRESS=02:00:00:00:00:01
sh mac/build.sh --stage
```

The build prints a staged bundle path. Use `codesign --verify --strict` on it. The default signature is ad hoc. For a stable local identity set SIGN_ID to an existing suitable signing identity before building. Rebuilding may require renewed macOS approvals. Keep a separate private backup of any installed app before replacing it.

While idle, run `sh mac/build.sh` to install under ~/Applications. For a foreground test run the following in Terminal. Leave it running.

```sh
"$HOME/Applications/Soundcore Mic Bridge.app/Contents/MacOS/soundcore-mic-bridge"
```

Review macOS requests yourself. Bluetooth controls the pendant, microphone access supports forwarding, and Accessibility supports local shortcut handling. Select the Work in Hex. A quick Right Command tap maps to F18. The bridge also handles left Control + left Option + D/A/T and can hide the Mac pointer while Synergy is on the PC. It may restore the previous output if macOS selects the pendant speaker. Review these behaviors before enabling login startup.

For optional startup use a user LaunchAgent with the absolute executable path as ProgramArguments, RunAtLoad and KeepAlive. Set StandardOutPath and StandardErrorPath to a private log outside the repository. Only enable after stopping the foreground instance. For local-only use leave SOUNDCORE_LAN unset.

## 3. Windows extension

Only proceed on an isolated trusted link. The optional server binds all IPv4 interfaces when started with SOUNDCORE_LAN=1. Transport has no encryption. Never forward the port or share the token publicly. Use Synergy with the Mac log at ~/Library/Logs/Synergy/synergy.jsonl and confirm enter/leave transitions. Stop if routing is ambiguous.

1. Install Hex in its standard per-user Windows location and obtain [VB-CABLE](https://vb-audio.com/Cable/) separately. Select CABLE Output as the Windows Hex input. Keep your normal speakers. The receiver targets CABLE Input. No driver or driver installer is included.
2. From an x64 VS 2022 Developer Command Prompt with C++ tools and Windows SDK, run `windows\build.cmd test`, then `windows\build.cmd`. The resulting executable is in the repository root.
3. Create %LOCALAPPDATA%\SoundcoreMicBridge privately. Put config.json there with the Mac address for your trusted link. Replace this documentation address.
   ```json
   {"host":"192.0.2.1","port":47891,"fallback_hosts":[],"auto_switch_default_mic":false,"pendant_switch_mic":false,"always_warm":false}
   ```
4. The Mac creates a private file named token under ~/Library/Application Support/SoundcoreMicBridge at first run. Transfer that file directly through an existing private channel into the Windows directory. Never paste its contents into a command, issue, agent chat or repo.
5. Start the Mac executable with `SOUNDCORE_LAN=1` in its environment. Run `.\soundcore-mic-bridge.exe --tray` on Windows. Check status.json in each machine's bridge directory for connection and cable readiness. Keep automatic switching off until validated. Optional startup is a per-user logon task invoking the same executable with --tray.

## Verify and roll back

Test two short cycles on each screen, a long clip, an idle period and both T3/Hex start orders. Confirm both apps hear speech and return to idle. Never infer success from vibration alone. Check the Mac event log for a physical frame, routing, Hex start/stop and transcription separately. Logs and status can identify devices, accounts and processes. Do not upload them raw.

If stuck, focus the intended field and run `hex dictation stop` on the recording machine or use F18 on the Mac. Cancel discards the recording. For a missing start, check the selected screen and input, wait for idle recovery and try again. Do not disconnect Bluetooth during capture.

To undo, finish recording, disable only startup jobs created here, exit the tray and stop the foreground bridge with Ctrl+C. Restore previous app bundles, input devices, shortcuts and backed-up Hex config. Remove Clear dictation from Output before removing its config. Keep unrelated settings and drivers intact.
