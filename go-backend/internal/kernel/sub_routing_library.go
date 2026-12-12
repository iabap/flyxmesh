package kernel

import (
	"encoding/json"
	"fmt"
	"io"
	"strings"

	"gopkg.in/yaml.v3"
)

// Keep literal rules portable to lightweight clients. The limits bound both
// parsing work and the expanded configuration (including DNS policy).
const (
	maxLibraryRules     = 12000
	maxLibraryBytes     = 256 << 10
	maxRoutingLibraries = 4
)

type RoutingLibraryRef struct {
	ID     int64  `json:"id"`
	Target string `json:"target"`
}

// LibrarySnapshot deliberately has no URL. It is resolved by the panel,
// never accepted in a subscription request.
type LibrarySnapshot struct {
	Name, Content string
}

type ruleAccumulator struct {
	lines strings.Builder
	seen  map[routingMatch]bool
}

func (a *ruleAccumulator) add(value, kind string) error {
	value = strings.TrimSpace(value)
	if kind == "domain" {
		value = "domain:" + value
	}
	m, err := parseRoutingMatch(value)
	if err != nil || kind != "" && m.kind != kind {
		return fmt.Errorf("需要有效的域名或 IP 网段")
	}
	if a.seen[m] {
		return nil
	}
	a.seen[m] = true
	if m.kind == "domain" {
		a.lines.WriteString("domain:")
	}
	a.lines.WriteString(m.value)
	a.lines.WriteByte('\n')
	if len(a.seen) > maxLibraryRules || a.lines.Len() > maxLibraryBytes {
		return fmt.Errorf("单个规则库最多 12000 条，规范化后不能超过 256 KiB")
	}
	return nil
}

func (a *ruleAccumulator) line(line string, clash bool) error {
	if strings.Contains(line, ",") {
		parts := strings.Split(line, ",")
		if len(parts) != 2 && !(len(parts) == 3 && strings.EqualFold(strings.TrimSpace(parts[2]), "no-resolve")) {
			return fmt.Errorf("规则库不能指定出口或附加条件")
		}
		kind := strings.ToUpper(strings.TrimSpace(parts[0]))
		value := strings.TrimSpace(parts[1])
		switch kind {
		case "DOMAIN", "HOST":
			return a.add(value, "domain")
		case "DOMAIN-SUFFIX", "HOST-SUFFIX":
			return a.add(value, "domain_suffix")
		case "IP-CIDR", "IP-CIDR6", "IP6-CIDR":
			return a.add(value, "ip_cidr")
		default:
			return fmt.Errorf("不支持此规则类型")
		}
	}
	if strings.HasPrefix(line, "+.") {
		return a.add(line[2:], "domain_suffix")
	}
	if clash {
		if strings.Contains(line, "/") {
			return a.add(line, "ip_cidr")
		}
		return a.add(line, "domain")
	}
	return a.add(line, "")
}

// ParseRuleLibrary reduces a source to typed literals only. Unsupported
// predicates, logical expressions, redirects and raw actions are errors:
// ignoring just one condition can broaden an imported rule.
func ParseRuleLibrary(format, body string) (content string, count int, err error) {
	a := ruleAccumulator{seen: map[routingMatch]bool{}}
	body = strings.TrimSpace(strings.TrimPrefix(body, "\ufeff"))
	if len(body) > 5<<20 {
		return "", 0, fmt.Errorf("规则文件超过 5 MiB")
	}
	switch format {
	case "mrs-domain", "mrs-ipcidr":
		// Mihomo's MRS export is one literal per line. A bare name is
		// exact here, unlike the panel's hand-written suffix shorthand.
		for i, line := range strings.Split(body, "\n") {
			line = strings.TrimSpace(line)
			if line == "" {
				continue
			}
			kind := "ip_cidr"
			if format == "mrs-domain" {
				kind = "domain"
				if strings.HasPrefix(line, "+.") {
					kind = "domain_suffix"
					line = line[2:]
				}
			}
			if err := a.add(line, kind); err != nil {
				return "", 0, fmt.Errorf("MRS 第 %d 条：%w", i+1, err)
			}
		}
	case "text":
		for i, line := range strings.Split(body, "\n") {
			line, _, _ = strings.Cut(line, "#")
			line = strings.TrimSpace(line)
			if line == "" || strings.HasPrefix(line, "//") || strings.HasPrefix(line, "!") {
				continue
			}
			if err := a.line(line, false); err != nil {
				return "", 0, fmt.Errorf("第 %d 行：%w", i+1, err)
			}
		}
	case "clash":
		// Accept the ordinary block sequence, including quoted values and
		// comments. Do not expand YAML aliases or accept multiple documents.
		var doc yaml.Node
		dec := yaml.NewDecoder(strings.NewReader(body))
		if err := dec.Decode(&doc); err != nil || len(doc.Content) != 1 || doc.Content[0].Kind != yaml.MappingNode || len(doc.Content[0].Content) != 2 || doc.Content[0].Content[0].Value != "payload" || doc.Content[0].Content[1].Kind != yaml.SequenceNode || dec.Decode(&yaml.Node{}) != io.EOF {
			return "", 0, fmt.Errorf("需要只含 payload 列表的 Clash YAML")
		}
		for _, n := range doc.Content[0].Content[1].Content {
			if n.Kind != yaml.ScalarNode || n.Tag != "!!str" {
				return "", 0, fmt.Errorf("第 %d 行需要字符串规则", n.Line)
			}
			if err := a.line(strings.TrimSpace(n.Value), true); err != nil {
				return "", 0, fmt.Errorf("第 %d 行：%w", n.Line, err)
			}
		}
	case "singbox":
		var src struct {
			Version int                          `json:"version"`
			Rules   []map[string]json.RawMessage `json:"rules"`
		}
		dec := json.NewDecoder(strings.NewReader(body))
		dec.DisallowUnknownFields()
		if dec.Decode(&src) != nil || dec.Decode(new(any)) != io.EOF || src.Version < 1 || src.Version > 5 {
			return "", 0, fmt.Errorf("需要 sing-box 源格式的 version 和 rules")
		}
		for i, rule := range src.Rules {
			for k := range rule {
				if k != "domain" && k != "domain_suffix" && k != "ip_cidr" {
					return "", 0, fmt.Errorf("第 %d 条仅支持 domain、domain_suffix 和 ip_cidr", i+1)
				}
			}
			if len(rule) == 0 {
				return "", 0, fmt.Errorf("第 %d 条规则为空", i+1)
			}
			for _, kind := range []string{"domain", "domain_suffix", "ip_cidr"} {
				raw, ok := rule[kind]
				if !ok {
					continue
				}
				var list []string
				if json.Unmarshal(raw, &list) != nil {
					var v string
					if json.Unmarshal(raw, &v) != nil {
						return "", 0, fmt.Errorf("第 %d 条规则格式无效", i+1)
					}
					list = []string{v}
				}
				if len(list) == 0 {
					return "", 0, fmt.Errorf("第 %d 条规则为空", i+1)
				}
				for _, value := range list {
					if err := a.add(value, kind); err != nil {
						return "", 0, fmt.Errorf("第 %d 条：%w", i+1, err)
					}
				}
			}
		}
	default:
		return "", 0, fmt.Errorf("未知规则库格式")
	}
	if len(a.seen) == 0 {
		return "", 0, fmt.Errorf("没有有效的分流规则")
	}
	return a.lines.String(), len(a.seen), nil
}

func (p *SubscriptionRouting) LibraryIDs() []int64 {
	var ids []int64
	for _, ref := range p.Libraries {
		ids = append(ids, ref.ID)
	}
	if p.Mode == "gfw" {
		ids = append(ids, p.GFWLibraryID)
	}
	return ids
}

func (p *SubscriptionRouting) BindLibraries(libraries map[int64]LibrarySnapshot) {
	p.snapshots = libraries
}

func (p *SubscriptionRouting) validateLibraries() error {
	ids := p.LibraryIDs()
	if len(ids) > maxRoutingLibraries {
		return fmt.Errorf("每个方案最多引用 4 个规则库，含 GFW 名单")
	}
	seen := map[int64]bool{}
	for _, id := range ids {
		if id <= 0 || seen[id] {
			return fmt.Errorf("请选择有效且不重复的规则库")
		}
		seen[id] = true
	}
	for _, ref := range p.Libraries {
		switch ref.Target {
		case "proxy", "direct", "reject":
		default:
			return fmt.Errorf("规则库的出口无效")
		}
	}
	return nil
}

// Re-parse snapshots even when they came from a panel backup. No raw
// expression or outbound from the source is passed through.
func (p *SubscriptionRouting) librarySteps(ref RoutingLibraryRef, source string) ([]ruleStep, error) {
	snapshot, ok := p.snapshots[ref.ID]
	if !ok || len(snapshot.Content) > maxLibraryBytes {
		return nil, fmt.Errorf("规则库 %d 缺失或无效，请刷新规则库", ref.ID)
	}
	target := map[string]string{"proxy": builderMain, "direct": "DIRECT", "reject": "REJECT"}[ref.Target]
	grouped := map[string][]routingMatch{}
	count := 0
	for _, line := range strings.Split(snapshot.Content, "\n") {
		if line == "" {
			continue
		}
		m, err := parseRoutingMatch(line)
		count++
		if err != nil || count > maxLibraryRules {
			return nil, fmt.Errorf("规则库 %d 缓存无效，请刷新规则库", ref.ID)
		}
		grouped[m.kind] = append(grouped[m.kind], m)
	}
	if count == 0 {
		return nil, fmt.Errorf("规则库 %d 为空，请刷新规则库", ref.ID)
	}
	var steps []ruleStep
	for _, kind := range []string{"domain", "domain_suffix", "ip_cidr"} {
		if matches := grouped[kind]; len(matches) > 0 {
			steps = append(steps, ruleStep{matches: matches, target: target, source: source, library: snapshot.Name})
		}
	}
	return steps, nil
}
