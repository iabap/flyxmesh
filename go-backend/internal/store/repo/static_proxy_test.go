package repo

import (
	"testing"
	"time"

	"go-backend/internal/store/model"
)

func TestStaticProxyTablesAndTransactions(t *testing.T) {
	r, err := Open(t.TempDir() + "/static-proxy-repo.db")
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()

	for _, tbl := range []interface{}{
		&model.StaticProxy{},
		&model.StaticProxyBinding{},
		&model.StaticProxyBindingGroup{},
		&model.StaticProxyKernelSync{},
	} {
		if !r.DB().Migrator().HasTable(tbl) {
			t.Fatalf("expected table %T to exist after AutoMigrate", tbl)
		}
	}

	now := time.Now().UnixMilli()
	p := &model.StaticProxy{
		Name:               "US Static 1",
		Protocol:           model.StaticProxyProtocolSOCKS5,
		Host:               "198.51.100.5",
		Port:               1080,
		Username:           "user",
		PasswordCiphertext: "v1:cipher",
		Enabled:            true,
		Revision:           1,
		CreatedAt:          now,
		UpdatedAt:          now,
	}
	if err := r.CreateStaticProxy(p); err != nil {
		t.Fatal(err)
	}

	if err := r.CreateNodeKernel(&model.NodeKernel{ID: 2, NodeID: 1, Version: "25.10.15", KernelType: "xray"}); err != nil {
		t.Fatal(err)
	}
	if err := r.CreateNodeInbound(&model.NodeInbound{ID: 10, NodeID: 1, KernelID: 2, Protocol: "vless", Port: 1234}); err != nil {
		t.Fatal(err)
	}
	b := &model.StaticProxyBinding{
		Name:                 "Bind 1",
		StaticProxyID:        p.ID,
		SourceType:           model.StaticProxySourceNode,
		SourceID:             10,
		TargetNodeID:         1,
		TargetKernelID:       2,
		TargetInboundID:      10,
		CredentialID:         "11111111-1111-4111-8111-111111111111",
		CredentialCiphertext: "v1:cred",
		Enabled:              true,
		CreatedAt:            now,
		UpdatedAt:            now,
	}
	if err := r.CreateStaticProxyBindingTx(b, []int64{99}, now); err != nil {
		t.Fatal(err)
	}
	if b.RouteUser != "static-bind-1" {
		t.Fatalf("expected canonical route_user static-bind-1, got %q", b.RouteUser)
	}

	// Referenced proxy cannot be deleted.
	cnt, err := r.DeleteStaticProxyIfUnused(p.ID)
	if err != nil || cnt != 1 {
		t.Fatalf("expected delete guard count=1, got cnt=%d err=%v", cnt, err)
	}

	// Stale revision probe update must be ignored.
	lat := int64(45)
	ok, err := r.UpdateStaticProxyProbeIfRevision(p.ID, 999, model.StaticProxyStatusOnline, "203.0.113.5", &lat, "ok", now)
	if err != nil || ok {
		t.Fatalf("expected stale revision probe update to return false, got ok=%v err=%v", ok, err)
	}
	ok, err = r.UpdateStaticProxyProbeIfRevision(p.ID, p.Revision, model.StaticProxyStatusOnline, "203.0.113.5", &lat, "ok", now)
	if err != nil || !ok {
		t.Fatalf("expected matching revision probe update to succeed, got ok=%v err=%v", ok, err)
	}

	syncRec, err := r.GetStaticProxyKernelSync(2)
	if err != nil || syncRec == nil || syncRec.Status != model.StaticProxySyncPending || syncRec.DesiredRevision != 1 {
		t.Fatalf("unexpected kernel sync record: %+v err=%v", syncRec, err)
	}
	if err := r.MarkStaticProxyKernelApplied(2, 1, "hash-abc", nil, now+10); err != nil {
		t.Fatal(err)
	}
	syncRec, _ = r.GetStaticProxyKernelSync(2)
	if syncRec.Status != model.StaticProxySyncApplied || syncRec.AppliedHash != "hash-abc" {
		t.Fatalf("expected applied sync record, got %+v", syncRec)
	}

	if ok, err := r.UpdateStaticProxyProbeIfRevision(p.ID, p.Revision, model.StaticProxyStatusOffline, "", nil, "old", now-1); err != nil || ok {
		t.Fatalf("older result replaced newer telemetry: ok=%v err=%v", ok, err)
	}

	// A newer desire must remain pending if the older payload returns late.
	expiresAt := now + 25
	if err := r.MarkStaticProxyKernelsPending(map[int64]int64{2: 1}, now+11); err != nil {
		t.Fatal(err)
	}
	if err := r.MarkStaticProxyKernelApplied(2, 1, "hash-abc", &expiresAt, now+12); err != nil {
		t.Fatal(err)
	}
	syncRec, _ = r.GetStaticProxyKernelSync(2)
	if syncRec.AppliedRevision != 1 || syncRec.DesiredRevision != 2 || syncRec.Status != model.StaticProxySyncPending {
		t.Fatalf("stale acknowledgement advanced revision: %+v", syncRec)
	}
	if err := r.MarkStaticProxyKernelApplied(2, 2, "hash-def", &expiresAt, now+30); err != nil {
		t.Fatal(err)
	}
	if err := r.QueueExpiredStaticProxyKernels(now + 31); err != nil {
		t.Fatal(err)
	}
	syncRec, _ = r.GetStaticProxyKernelSync(2)
	if syncRec.DesiredRevision != 3 || syncRec.Status != model.StaticProxySyncPending {
		t.Fatalf("acknowledgement after expiry hid the expired payload: %+v", syncRec)
	}

	token := "token-hash"
	if err := r.SetStaticProxyBindingToken(b, &token, now+35); err != nil {
		t.Fatal(err)
	}
	stale, _ := r.GetStaticProxyBinding(b.ID)
	if err := r.SetStaticProxyBindingToken(stale, nil, now+36); err != nil {
		t.Fatal(err)
	}
	stale.Name = "stale edit"
	if err := r.UpdateStaticProxyBindingTx(stale, false, nil, map[int64]int64{2: 1}, now+37); err == nil {
		t.Fatal("stale binding edit succeeded after token revocation")
	}
	fresh, _ := r.GetStaticProxyBinding(b.ID)
	if fresh.ExportTokenHash != nil || fresh.Name == stale.Name {
		t.Fatalf("stale edit overwrote revocation: %+v", fresh)
	}
	if err := r.DeleteStaticProxyBindingTx(fresh, now+38); err != nil {
		t.Fatal(err)
	}
	if err := r.SetStaticProxyBindingEnabled(fresh, true, now+39); err == nil {
		t.Fatal("toggle resurrected a deleted binding")
	}

}
