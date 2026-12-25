import { assert } from "tigerweb-node";

// An amount as the shop shows it: 1250 is "$12.50". Every amount in the
// database is a whole number of cents, never below zero (schema.sql).
export function price(cents: number): string {
  assert(Number.isSafeInteger(cents));
  assert(cents >= 0);
  return "$" + (cents / 100).toFixed(2);
}
