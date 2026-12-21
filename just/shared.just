# The recipes the actions run in a caller's workspace, each with the pinned just its action installs first, as
# setup-just does: $RUNNER_TEMP/just/just --justfile <the action's copy of this file> --working-directory
# $GITHUB_WORKSPACE <recipe>. Only shared recipes go here: the repository's own dev recipes are in the root
# justfile, which a caller never reaches.
# A recipe that runs another calls {{ just_executable() }} --justfile {{ justfile() }}, never a bare
# `just`, which would find the caller's justfile, or no just at all.

import 'act.just'
import 'checkout.just'
import 'ext.just'
import 'lint.just'
import 'module.just'
import 'publish.just'
import 'release.just'
import 'rpm.just'
import 'sysext.just'
import 'runner.just'
