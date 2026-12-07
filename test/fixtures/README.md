# Homebrew compatibility fixtures

These unmodified files come from Homebrew/brew commit
`53c5856230b72e866ee4da77cfb9d39880291a99` unless otherwise noted.

- `homebrew-curl.sh`: `Library/Homebrew/utils/curl.sh`
- `homebrew-tool.sh`: `Library/Homebrew/utils/tool.sh`

They exercise the actual upstream functions, rather than a replacement model.
See `HOMEBREW-LICENSE.txt` for the upstream BSD-2-Clause license.

The packaged `libexec/reviewed-auto-update.sh` is the unmodified upstream
`Library/Homebrew/utils/auto-update.sh` from commit
`42556c92849ba3256534196f2c4c9411bd67e5f5`. The compatibility tests also
use it as their reference script.

`curl-selection-v1.sh` is the exact inline patch shipped by brew-curl-aria2 v0.6.0.
