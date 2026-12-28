#!/bin/sh

cd "$(dirname "$0")/.." || exit 1

openssl x509 -enddate -noout -in certs/bhenning.fullchain.pem
openssl x509 -enddate -noout -in certs/brianhenning.fullchain.pem

exit 0
