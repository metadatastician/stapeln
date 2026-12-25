# SPDX-License-Identifier: MPL-2.0
# Consumer recipe for a repository minted from rsr-template-repo.
# Paste into build/just/container.just. STAPELN_HOME is a checkout of
# metadatastician/stapeln at a pinned commit.
#
# The design is the source of truth; build/container/stapeln/ is its output.
# Commit the design. Regenerate the bundle; do not hand-edit it.

# Compile build/container/stapeln.design.json to the stapeln bundle, or refuse.
container-stapeln-compile author email license owner:
    "${STAPELN_HOME:?set STAPELN_HOME to a stapeln checkout}/scripts/stapeln-compile.sh" \
        --design build/container/stapeln.design.json \
        --out build/container/stapeln \
        --author "{{author}}" --email "{{email}}" --license "{{license}}" --owner "{{owner}}"

# Gate only: write the report, emit nothing. For CI on the consumer side.
container-stapeln-check author email license owner:
    "${STAPELN_HOME:?set STAPELN_HOME to a stapeln checkout}/scripts/stapeln-compile.sh" \
        --design build/container/stapeln.design.json \
        --out build/container/.stapeln-report --report-only \
        --author "{{author}}" --email "{{email}}" --license "{{license}}" --owner "{{owner}}"
