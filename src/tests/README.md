# Launch checks

Each check starts a built client, sees its window open and closes it again:
[linux/launch-check](linux/launch-check), [macos/launch-check](macos/launch-check)
and [windows/launch-check.ps1](windows/launch-check.ps1). The first lines of each
say how to run it.

The unit tests are in [the shared package](../Packages/DiskitKit/Tests/) and
[the macOS app's tests](../DiskitAppTests/).
