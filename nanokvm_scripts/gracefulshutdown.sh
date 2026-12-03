#!/bin/bash
# Ask the OS to shut down: a short press of the power button. Returns once the press is sent.
. "$(dirname "$0")/common.sh"
machine_soft_off
