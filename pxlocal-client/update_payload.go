package main

import (
	"context"
	"debug/macho"
	"debug/pe"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
)

// Only files distributed by the desktop build belong to an update. In
// particular, the local cores directory may also contain user-managed files.
func desktopPayloadFiles(windows, full bool) []string {
	exe := func(name string) string {
		if windows {
			return name + ".exe"
		}
		return name
	}
	files := []string{exe("FlyxMesh")}
	if full {
		for _, name := range []string{exe("mihomo"), exe("sing-box"), exe("xray"), "geoip.dat", "geosite.dat"} {
			files = append(files, filepath.Join("cores", name))
		}
	}
	return files
}

func matchesUpdateBinary(file, platform, arch string) bool {
	switch platform {
	case "windows":
		image, err := pe.Open(file)
		if err != nil {
			return false
		}
		defer image.Close()
		return image.Characteristics&pe.IMAGE_FILE_EXECUTABLE_IMAGE != 0 &&
			image.Characteristics&pe.IMAGE_FILE_DLL == 0 &&
			((arch == "amd64" && image.Machine == pe.IMAGE_FILE_MACHINE_AMD64) ||
				(arch == "arm64" && image.Machine == pe.IMAGE_FILE_MACHINE_ARM64))
	case "darwin":
		image, err := macho.Open(file)
		if err != nil {
			return false
		}
		defer image.Close()
		return image.Type == macho.TypeExec &&
			((arch == "amd64" && image.Cpu == macho.CpuAmd64) ||
				(arch == "arm64" && image.Cpu == macho.CpuArm64))
	}
	return false
}

func validateDesktopPayload(ctx context.Context, extracted, platform, arch, variant string) error {
	dir := extracted
	if platform == "darwin" {
		dir = filepath.Join(dir, "FlyxMesh.app", "Contents", "MacOS")
	}
	full := variant != "https-only"
	_, err := os.Lstat(filepath.Join(dir, "cores"))
	if !full && !errors.Is(err, os.ErrNotExist) {
		return errors.New("更新包与当前仅 HTTPS 版不匹配，请重新检查")
	}
	for _, relative := range desktopPayloadFiles(platform == "windows", full) {
		if err := ctx.Err(); err != nil {
			return err
		}
		path := filepath.Join(dir, relative)
		info, err := os.Lstat(path)
		if err != nil || !info.Mode().IsRegular() || info.Size() == 0 {
			return errors.New("更新包缺少客户端或内核文件，请确认安装版本")
		}
		if strings.HasSuffix(path, ".dat") {
			continue
		}
		if (platform == "darwin" && info.Mode().Perm()&0111 == 0) || !matchesUpdateBinary(path, platform, arch) {
			return errors.New("更新包的程序格式或处理器架构不匹配，请查看发布页")
		}
	}
	return nil
}

// Copy before asking the app to quit. All later replacements are same-volume
// operations, even when the system temp directory is on another drive.
func prepareWindowsFiles(ctx context.Context, extracted, exe string, full bool) (string, error) {
	dir, name := filepath.Dir(exe), filepath.Base(exe)
	if !filepath.IsAbs(exe) || !strings.EqualFold(filepath.Ext(name), ".exe") {
		return "", errors.New("无法定位当前程序路径")
	}
	work, err := os.MkdirTemp(dir, ".flyx-install-*")
	if err != nil {
		return "", errors.New("当前程序目录没有写入权限，请手动下载更新")
	}
	ready := false
	defer func() {
		if !ready {
			_ = os.RemoveAll(work)
		}
	}()

	if full {
		info, err := os.Lstat(filepath.Join(dir, "cores"))
		if (err == nil && !info.IsDir()) || (err != nil && !errors.Is(err, os.ErrNotExist)) {
			return "", errors.New("无法安全更新本地内核目录，请手动下载更新")
		}
	}
	files := desktopPayloadFiles(true, full)
	if info, err := os.Lstat(filepath.Join(extracted, "使用说明.txt")); err == nil && info.Mode().IsRegular() {
		files = append(files, "使用说明.txt")
	}
	for _, relative := range files {
		if err := ctx.Err(); err != nil {
			return "", err
		}
		dest := relative
		if relative == "FlyxMesh.exe" {
			dest = name
		}
		previous, err := os.Lstat(filepath.Join(dir, dest))
		if (err == nil && !previous.Mode().IsRegular()) || (err != nil && !errors.Is(err, os.ErrNotExist)) {
			return "", errors.New("待更新文件不可写或路径异常，请检查安装目录")
		}
		if err := copyUpdateFile(ctx, filepath.Join(extracted, relative), filepath.Join(work, "new", dest)); err != nil {
			return "", errors.New("无法暂存更新文件，请检查程序目录的权限和剩余空间")
		}
	}
	ready = true
	return work, nil
}

func copyUpdateFile(ctx context.Context, source, dest string) error {
	input, err := os.Open(source)
	if err != nil {
		return err
	}
	defer input.Close()
	if err := os.MkdirAll(filepath.Dir(dest), 0700); err != nil {
		return err
	}
	output, err := os.OpenFile(dest, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	_, err = io.Copy(output, updateReader{ctx: ctx, src: input})
	if err == nil {
		err = output.Sync()
	}
	return errors.Join(err, output.Close())
}
