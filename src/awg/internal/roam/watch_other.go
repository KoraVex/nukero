//go:build !darwin

package roam

import "context"

// Watch has no route socket to read off macOS; the send-error and
// unanswered-handshake signals still apply.
func Watch(context.Context) (<-chan struct{}, error) { return nil, nil }
