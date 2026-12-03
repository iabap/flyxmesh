package static_proxy

import (
	"fmt"
	"net"
	"net/url"
	"strconv"
	"strings"

	"go-backend/internal/store/model"
)

// ImportOptions controls how pasted proxy lines are parsed.
type ImportOptions struct {
	DefaultProtocol string `json:"defaultProtocol"`
	RemarkSeparator string `json:"remarkSeparator"`
}

// ImportParsedEntry holds the validated fields for one imported proxy line.
// Password is kept internal for persistence and omitted from JSON previews.
type ImportParsedEntry struct {
	Line        int    `json:"line"`
	RawMasked   string `json:"rawMasked"`
	Name        string `json:"name"`
	Protocol    string `json:"protocol"`
	Host        string `json:"host"`
	Port        int    `json:"port"`
	Username    string `json:"username"`
	Password    string `json:"-"`
	HasPassword bool   `json:"hasPassword"`
	Remark      string `json:"remark"`
	Valid       bool   `json:"valid"`
	ErrorCode   string `json:"errorCode,omitempty"`
	Error       string `json:"error,omitempty"`
}

// ImportPreviewResult summarizes a batch import parse.
type ImportPreviewResult struct {
	Items        []ImportParsedEntry `json:"items"`
	TotalCount   int                 `json:"totalCount"`
	ValidCount   int                 `json:"validCount"`
	InvalidCount int                 `json:"invalidCount"`
}

// NormalizeProtocol normalizes supported static proxy protocols.
func NormalizeProtocol(raw string) (string, bool) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "socks5", "socks", "socks5h":
		return model.StaticProxyProtocolSOCKS5, true
	case "http":
		return model.StaticProxyProtocolHTTP, true
	default:
		return "", false
	}
}

// ParseImportLines parses multi-line proxy lists in common vendor formats:
//   - socks5://[user[:pass]@]host:port[#remark]
//   - http://[user[:pass]@]host:port[#remark]
//   - host:port[:user:pass] (and [ipv6]:port[:user:pass])
//
// An optional remarkSeparator (e.g. "|" or ",") splits trailing remarks before
// parsing the endpoint.
func ParseImportLines(text string, opts ImportOptions) ImportPreviewResult {
	defaultProto, ok := NormalizeProtocol(opts.DefaultProtocol)
	if !ok {
		defaultProto = model.StaticProxyProtocolSOCKS5
	}
	sep := opts.RemarkSeparator
	// Preserve explicit space separator if caller passed " ", otherwise trim.
	if sep != " " && sep != "\t" {
		sep = strings.TrimSpace(sep)
	}

	normalized := strings.ReplaceAll(strings.ReplaceAll(text, "\r\n", "\n"), "\r", "\n")
	rawLines := strings.Split(normalized, "\n")

	var res ImportPreviewResult
	seen := make(map[string]int)
	for idx, rawLine := range rawLines {
		trimmed := strings.TrimSpace(rawLine)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") || strings.HasPrefix(trimmed, "//") {
			continue
		}
		lineNum := idx + 1
		res.TotalCount++
		entry := parseSingleImportLine(lineNum, trimmed, defaultProto, sep)
		if entry.Valid {
			dedupeKey := fmt.Sprintf("%s|%s|%d|%s", entry.Protocol, strings.ToLower(entry.Host), entry.Port, entry.Username)
			if prevLine, dup := seen[dedupeKey]; dup {
				entry.Valid = false
				entry.ErrorCode = "duplicate_in_batch"
				entry.Error = fmt.Sprintf("与第 %d 行重复", prevLine)
			} else {
				seen[dedupeKey] = lineNum
			}
		}
		if entry.Valid {
			res.ValidCount++
		} else {
			res.InvalidCount++
		}
		res.Items = append(res.Items, entry)
	}
	if res.Items == nil {
		res.Items = []ImportParsedEntry{}
	}
	return res
}

func parseSingleImportLine(lineNum int, line, defaultProto, remarkSep string) ImportParsedEntry {
	entry := ImportParsedEntry{
		Line:      lineNum,
		RawMasked: "***",
	}

	spec := line
	var remark string
	if remarkSep != "" {
		// When using a custom separator, split the trailing remark. For "#" inside
		// a URL, url.Parse handles fragment directly unless remarkSep != "#".
		if remarkSep != "#" || !strings.Contains(spec, "://") {
			start := 0
			if scheme := strings.Index(spec, "://"); scheme >= 0 {
				authority := spec[scheme+3:]
				if end := strings.IndexAny(authority, "/?#"); end >= 0 {
					authority = authority[:end]
				}
				if at := strings.LastIndex(authority, "@"); at >= 0 {
					start = scheme + 3 + at + 1
				}
			}
			if pos := strings.Index(spec[start:], remarkSep); pos >= 0 {
				pos += start
				remark = strings.TrimSpace(spec[pos+len(remarkSep):])
				spec = strings.TrimSpace(spec[:pos])
			}
		}
	}

	if spec == "" {
		entry.ErrorCode = "empty_endpoint"
		entry.Error = "缺少代理地址"
		return entry
	}

	if strings.Contains(spec, "://") {
		u, err := url.Parse(spec)
		if err != nil {
			entry.ErrorCode = "invalid_uri"
			entry.Error = "URI 格式无效"
			return entry
		}
		proto, ok := NormalizeProtocol(u.Scheme)
		if !ok {
			entry.ErrorCode = "unsupported_protocol"
			entry.Error = "不支持该协议（仅支持 socks5 / http）"
			return entry
		}
		host := strings.TrimSpace(u.Hostname())
		portStr := strings.TrimSpace(u.Port())
		if host == "" || portStr == "" {
			entry.ErrorCode = "missing_host_or_port"
			entry.Error = "缺少主机或端口"
			return entry
		}
		port, err := parsePort(portStr)
		if err != nil {
			entry.ErrorCode = "invalid_port"
			entry.Error = err.Error()
			return entry
		}
		if !isValidProxyHost(host) {
			entry.ErrorCode = "invalid_host"
			entry.Error = "主机名或 IP 格式无效"
			return entry
		}
		if u.User != nil {
			entry.Username = u.User.Username()
			if pass, hasPass := u.User.Password(); hasPass {
				entry.Password = pass
				entry.HasPassword = pass != ""
			}
		}
		if remark == "" && strings.TrimSpace(u.Fragment) != "" {
			remark = strings.TrimSpace(u.Fragment)
		}
		entry.Protocol = proto
		entry.Host = host
		entry.Port = port
	} else {
		// Accept host:port, host:port:user:pass, [ipv6]:port, [ipv6]:port:user:pass.
		// Also strip optional trailing #remark when remarkSep wasn't specified.
		if remarkSep == "" {
			if pos := strings.Index(spec, "#"); pos >= 0 {
				remark = strings.TrimSpace(spec[pos+1:])
				spec = strings.TrimSpace(spec[:pos])
			}
		}
		host, port, user, pass, errCode, errMsg := parseDelimitedProxy(spec)
		if errCode != "" {
			entry.ErrorCode = errCode
			entry.Error = errMsg
			return entry
		}
		entry.Protocol = defaultProto
		entry.Host = host
		entry.Port = port
		entry.Username = user
		entry.Password = pass
		entry.HasPassword = pass != ""
	}

	entry.Remark = remark
	entry.Name = deriveImportedProxyName(remark, lineNum)
	entry.RawMasked = net.JoinHostPort(entry.Host, strconv.Itoa(entry.Port))
	if entry.Username != "" || entry.HasPassword {
		entry.RawMasked = entry.Protocol + "://***@" + entry.RawMasked
	}
	entry.Valid = true
	return entry
}

func parseDelimitedProxy(spec string) (host string, port int, user, pass, errCode, errMsg string) {
	var rest string
	if strings.HasPrefix(spec, "[") {
		end := strings.Index(spec, "]")
		if end <= 1 {
			return "", 0, "", "", "invalid_host", "IPv6 地址括号不匹配"
		}
		host = strings.TrimSpace(spec[1:end])
		tail := spec[end+1:]
		if !strings.HasPrefix(tail, ":") {
			return "", 0, "", "", "missing_host_or_port", "缺少端口"
		}
		rest = tail[1:]
	} else {
		colon := strings.Index(spec, ":")
		if colon <= 0 {
			return "", 0, "", "", "missing_host_or_port", "格式应为 host:port 或 host:port:user:pass"
		}
		host = strings.TrimSpace(spec[:colon])
		rest = spec[colon+1:]
	}

	if !isValidProxyHost(host) {
		return "", 0, "", "", "invalid_host", "主机名或 IP 格式无效"
	}

	parts := strings.SplitN(rest, ":", 3)
	var err error
	port, err = parsePort(strings.TrimSpace(parts[0]))
	if err != nil {
		return "", 0, "", "", "invalid_port", err.Error()
	}

	switch len(parts) {
	case 1:
	case 2:
		if strings.TrimSpace(parts[1]) != "" {
			return "", 0, "", "", "incomplete_credentials", "认证凭据不完整，应为 host:port:user:pass"
		}
	case 3:
		user = parts[1]
		pass = parts[2]
		if user == "" && pass != "" {
			return "", 0, "", "", "incomplete_credentials", "提供了密码但缺少用户名"
		}
	}
	return host, port, user, pass, "", ""
}

func parsePort(raw string) (int, error) {
	p, err := strconv.Atoi(strings.TrimSpace(raw))
	if err != nil || p < 1 || p > 65535 {
		return 0, fmt.Errorf("端口必须在 1-65535 之间")
	}
	return p, nil
}

func isValidProxyHost(host string) bool {
	host = strings.TrimSpace(host)
	if host == "" || len(host) > 255 {
		return false
	}
	if strings.ContainsAny(host, " \t\r\n/\\?#@") {
		return false
	}
	if ip := net.ParseIP(strings.Trim(host, "[]")); ip != nil {
		return true
	}
	// Reject bare colon-separated strings that aren't valid IPv6.
	if strings.Contains(host, ":") {
		return false
	}
	labels := strings.Split(host, ".")
	for _, label := range labels {
		if label == "" || len(label) > 63 {
			return false
		}
	}
	return true
}

func deriveImportedProxyName(remark string, line int) string {
	name := strings.TrimSpace(remark)
	if name == "" {
		name = fmt.Sprintf("Static-Proxy-%d", line)
	}
	runes := []rune(name)
	if len(runes) > 100 {
		name = string(runes[:100])
	}
	return name
}
