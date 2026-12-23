#!/usr/bin/env bash
# Minimal keeper: charges every due subscription. Run on a cron.
# Usage: MANAGER=0x... RPC=robinhood_testnet PRIVATE_KEY=0x... ./script/keeper.sh
set -euo pipefail
: "${MANAGER:?}" "${RPC:?}" "${PRIVATE_KEY:?}"

total=$(cast call "$MANAGER" "nextSubscriptionId()(uint256)" --rpc-url "$RPC")
due=()
for ((id=1; id<total; id++)); do
  [[ $(cast call "$MANAGER" "isDue(uint256)(bool)" "$id" --rpc-url "$RPC") == "true" ]] && due+=("$id")
done
echo "${#due[@]} due subscription(s)"
[[ ${#due[@]} -eq 0 ]] && exit 0
ids="[$(IFS=,; echo "${due[*]}")]"
cast send "$MANAGER" "chargeBatch(uint256[])" "$ids" --rpc-url "$RPC" --private-key "$PRIVATE_KEY"