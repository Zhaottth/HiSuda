//go:build !linux

package host

import (
	"context"
	"errors"
)

// ServeGuest 仅在 Linux Guest 内支持。
func ServeGuest(context.Context, string, string) error {
	return errors.New("guest_unsupported_platform")
}
