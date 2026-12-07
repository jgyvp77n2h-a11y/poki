# The `file` tool: a computer hands the phone a file

Poki shares its Documents folder with Files (`UIFileSharingEnabled`), so a file written there
appears at **Files → On My iPhone → Poki** and can be tapped on the phone. That is how a
`.shortcut` file reaches Shortcuts' *Add Shortcut* sheet without any USB file transfer.

The tool is always listed on Local MCP, next to `shortcut`, whether or not `ask_poki` is on.

## Actions

| Call | Does |
|---|---|
| `{action: "put", path: "Shortcuts/Probe.shortcut", content_base64: "…"}` | Writes the bytes, making folders. Replaces a file already there. |
| `{action: "put", path: "notes.txt", content: "…"}` | The same for text, written as UTF-8. |
| `{action: "list", path: "Shortcuts"}` | Names what is there: size or `folder`, and the date. |
| `{action: "get", path: "notes.txt"}` | Reads it back as text; bytes that are not text come back as `content_base64`. |
| `{action: "mkdir", path: "Shortcuts"}` | Makes a folder. |
| `{action: "rm", path: "Shortcuts/Probe.shortcut"}` | Deletes one file or folder. |

Paths are relative to Documents (`Shortcuts/Probe.shortcut`). A path with `..`, a leading `/` or
nothing at all is refused before anything is touched, so a call cannot reach outside Documents.

## Limits

- `put` takes up to 6,000,000 base64 characters, about 4.5 MB of file.
- `get` reads up to 200 KB back (`too_big` above that): big files are for the computer, not an MCP answer.
- `list` names up to 200 entries of one folder.

## Importing a `.shortcut`

1. Put the file: `{action: "put", path: "Shortcuts/Say Hi.shortcut", content_base64: "…"}`.
2. On the phone: Files → On My iPhone → Poki → Shortcuts → tap the file.
3. Shortcuts opens the add sheet; the owner taps **Add Shortcut**.
4. Allow the name in **Settings → External Connections → Shortcuts**, then
   `{action: "run", name: "Say Hi"}`.

The file must be one Shortcuts exported itself (it carries Apple's signature). A plist written on
a computer is refused by iOS with *The shortcut cannot be opened*; that check is Apple's and no
change here can get around it.
