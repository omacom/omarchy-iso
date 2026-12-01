#!/bin/bash
#
# image-write-test.sh again, with the thread sanitizer in place of the address
# one, so a data race between the workers fails the test. The two cannot be
# built into one binary.

set -euo pipefail

IMAGE_WRITE_SANITIZE=thread exec bash "$(dirname -- "${BASH_SOURCE[0]}")/image-write-test.sh"
