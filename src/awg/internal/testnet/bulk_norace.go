//go:build !race

package testnet

// BulkBytes is the size of the /bulk download (50 MiB, the plan's e2e size).
const BulkBytes = 50 << 20
