#!/bin/sh
# For the NanoKVM web interface (Scripts menu). It hides the output of a script that fails, so
# problems are printed and the script always ends normally.
/etc/kvm/dc/dcctl force-off 2>&1
exit 0
