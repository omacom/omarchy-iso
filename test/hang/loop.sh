#!/bin/bash
# loop.sh <first n> <port> <deadline epoch>
for (( i = $1; $(date +%s) < $3; i++ )); do /w/test/hang/one.sh $i $2; done
