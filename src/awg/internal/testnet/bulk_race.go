//go:build race

package testnet

// BulkBytes is reduced under the race detector, which slows the gVisor
// stack by more than an order of magnitude; the full 50 MiB runs without it.
const BulkBytes = 2 << 20
