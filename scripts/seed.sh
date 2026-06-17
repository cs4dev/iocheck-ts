#!/usr/bin/env bash
# Seed iocheck with sample IOCs. Values are illustrative, not live threat intel.
set -euo pipefail
BASE="${BASE:-http://localhost:8081}"

post() {
  curl -sf -X POST "$BASE/ioc" -H 'content-type: application/json' -d "$1" >/dev/null
  echo "  + $1"
}

echo ">> seeding IPs"
post '{"type":"ip","value":"185.199.108.153","source":"feodo","score":85}'
post '{"type":"ip","value":"45.227.255.206","source":"abuseipdb","score":92}'
post '{"type":"ip","value":"103.224.182.246","source":"feodo","score":78}'
post '{"type":"ip","value":"194.165.16.77","source":"emergingthreats","score":88}'
post '{"type":"ip","value":"91.219.236.112","source":"abuseipdb","score":71}'
post '{"type":"ip","value":"23.95.132.5","source":"manual","score":60}'
post '{"type":"ip","value":"167.71.13.196","source":"abuseipdb","score":95}'
post '{"type":"ip","value":"5.181.156.252","source":"feodo","score":82}'

echo ">> seeding domains"
post '{"type":"domain","value":"malicious-update.example","source":"misp","score":90}'
post '{"type":"domain","value":"phish-login.example","source":"openphish","score":94}'
post '{"type":"domain","value":"fake-bank.example","source":"openphish","score":97}'
post '{"type":"domain","value":"crypto-drainer.example","source":"misp","score":88}'
post '{"type":"domain","value":"c2-server-01.example","source":"misp","score":99}'
post '{"type":"domain","value":"trojan-dropper.example","source":"alienvault-otx","score":86}'
post '{"type":"domain","value":"ransom-payment.example","source":"manual","score":92}'

echo ">> seeding sha256 hashes"
post '{"type":"sha256","value":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855","source":"virustotal","score":0}'
post '{"type":"sha256","value":"275a021bbfb6489e54d471899f7db9d1663fc695ec2fe2a2c4538aabf651fd0f","source":"virustotal","score":89}'
post '{"type":"sha256","value":"d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2","source":"hybrid-analysis","score":95}'
post '{"type":"sha256","value":"a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2","source":"manual","score":75}'
post '{"type":"sha256","value":"deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef","source":"manual","score":99}'
post '{"type":"sha256","value":"5feceb66ffc86f38d952786c6d696c79c2dbc239dd4e91b46729d73a27fb57e9","source":"virustotal","score":83}'

echo ">> done. Verify:"
curl -s "$BASE/lookup" -X POST -H 'content-type: application/json' \
  -d '{"type":"ip","value":"167.71.13.196"}'
echo
