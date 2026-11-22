package limit

import (
	"testing"
	"time"
)

func TestBucket(t *testing.T) {
	now := time.Unix(0, 0)
	b := NewBucket(10, 2, now)
	if !b.Allow(now) || !b.Allow(now) {
		t.Fatal("burst not allowed")
	}
	if b.Allow(now) {
		t.Fatal("third immediate frame allowed")
	}
	if !b.Allow(now.Add(150 * time.Millisecond)) {
		t.Fatal("refill missing")
	}
	if !b.Allow(now.Add(time.Second)) {
		t.Fatal("refill after a full second missing")
	}
}

func TestIPCount(t *testing.T) {
	s := NewIPCount()
	if !s.Acquire("1.2.3.4", 2) || !s.Acquire("1.2.3.4", 2) {
		t.Fatal("first two connections rejected")
	}
	if s.Acquire("1.2.3.4", 2) {
		t.Fatal("third connection allowed")
	}
	if !s.Acquire("5.6.7.8", 2) {
		t.Fatal("other ip rejected")
	}
	s.Release("1.2.3.4")
	if !s.Acquire("1.2.3.4", 2) {
		t.Fatal("slot not released")
	}
	if s.Count("5.6.7.8") != 1 {
		t.Fatalf("count=%d", s.Count("5.6.7.8"))
	}
}
