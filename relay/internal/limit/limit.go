// Package limit holds the relay's two resource bounds: a per-connection frame
// rate and a per-IP connection count.
package limit

import (
	"sync"
	"time"
)

// Bucket is a token bucket. It is not safe for concurrent use; each connection
// owns one and only its reader goroutine calls Allow.
type Bucket struct {
	tokens float64
	last   time.Time
	rate   float64
	burst  float64
}

func NewBucket(ratePerSecond, burst float64, now time.Time) *Bucket {
	return &Bucket{tokens: burst, last: now, rate: ratePerSecond, burst: burst}
}

func (b *Bucket) Allow(now time.Time) bool {
	if now.After(b.last) {
		b.tokens += now.Sub(b.last).Seconds() * b.rate
		if b.tokens > b.burst {
			b.tokens = b.burst
		}
		b.last = now
	}
	if b.tokens < 1 {
		return false
	}
	b.tokens--
	return true
}

// IPCount caps the number of live connections from one address.
type IPCount struct {
	mu     sync.Mutex
	counts map[string]int
}

func NewIPCount() *IPCount {
	return &IPCount{counts: make(map[string]int)}
}

// Acquire reserves one slot. It returns false when ip already holds max.
func (s *IPCount) Acquire(ip string, max int) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.counts[ip] >= max {
		return false
	}
	s.counts[ip]++
	return true
}

func (s *IPCount) Release(ip string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.counts[ip] <= 1 {
		delete(s.counts, ip)
		return
	}
	s.counts[ip]--
}

func (s *IPCount) Count(ip string) int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.counts[ip]
}
