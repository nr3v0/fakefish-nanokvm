#!/bin/bash
# Prints On or Off from the machine's power LED. Non-zero exit if it cannot be read.
. "$(dirname "$0")/common.sh"
power_status
