//go:build !windows && !darwin

package main

import (
	"context"
	"errors"
)

func selfUpdateSupported() bool { return false }

func prepareUpdateSwap(context.Context, string, string, string) (string, error) {
	return "", errors.New("当前平台暂不支持应用内自动更新")
}

func installStagedUpdate(_, _, _ string) error {
	return errors.New("当前平台暂不支持应用内自动更新")
}
