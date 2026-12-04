## Where wkb-dag-tox finds its pieces while it is being worked out:
## the engine (wkb-dag-ledger, branch `feeds`), nim-tuntox (the Tox binding,
## GPL-3), and a static c-toxcore + libsodium visible to pkg-config, which
## nim-tuntox asks at compile time.
##   WKB_PACKAGES    default ~/Documents/OneDrive/Coding/wkb-packages
##   WKB_TUNTOX_DIR  default ~/Documents/OneDrive/Coding/nim-tuntox
##   TOX_PREFIX      default ~/.local (lib64/pkgconfig or lib/pkgconfig)
import std/os

let home = getEnv("HOME")
proc firstDir(dirs: varargs[string]): string =
  ## The first that exists (the clones moved to the Desktop on 2026-12-01).
  for d in dirs:
    if dirExists(d): return d
  dirs[^1]
let packages = getEnv("WKB_PACKAGES", firstDir(home & "/Desktop/wkb-packages",
                                               home & "/Documents/OneDrive/Coding/wkb-packages"))
let tuntox = getEnv("WKB_TUNTOX_DIR", firstDir(home & "/Desktop/nim-tuntox",
                                               home & "/Documents/OneDrive/Coding/nim-tuntox"))
let prefix = getEnv("TOX_PREFIX", home & "/.local")

switch("path", packages & "/wkb-dag-ledger/src")
switch("path", tuntox & "/src")
switch("path", thisDir() & "/src")

var pc = getEnv("PKG_CONFIG_PATH")
for d in [prefix & "/lib64/pkgconfig", prefix & "/lib/pkgconfig"]:
  if dirExists(d): pc = d & (if pc.len > 0: ":" & pc else: "")
putEnv("PKG_CONFIG_PATH", pc)
