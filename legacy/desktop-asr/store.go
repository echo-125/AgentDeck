package main

import (
	"sync"
	"time"
)

// Record is one finished utterance, kept fully in memory (WAV included) so the
// UI can replay it and re-run it against another model or prompt.
type Record struct {
	ID         int64         `json:"id"`
	At         time.Time     `json:"at"`
	Source     string        `json:"source"` // "phone" or "upload"
	ClientIP   string        `json:"clientIP"`
	Model      string        `json:"model"`
	Raw        string        `json:"raw"`
	Text       string        `json:"text"`
	Corrected  bool          `json:"corrected"`
	MS         int64         `json:"ms"`
	Duration   time.Duration `json:"-"`
	DurationMS int64         `json:"durationMS"`
	Err        string        `json:"err"`
	WAV        []byte        `json:"-"`
}

const maxRecords = 20

// Store keeps the newest maxRecords utterances and fans out change events to
// any SSE subscribers.
type Store struct {
	mu      sync.RWMutex
	records []*Record
	nextID  int64
	subs    map[chan struct{}]struct{}
}

func NewStore() *Store {
	return &Store{subs: make(map[chan struct{}]struct{})}
}

func (s *Store) Add(r *Record) *Record {
	s.mu.Lock()
	s.nextID++
	r.ID = s.nextID
	if r.At.IsZero() {
		r.At = time.Now()
	}
	// Newest first.
	s.records = append([]*Record{r}, s.records...)
	if len(s.records) > maxRecords {
		s.records = s.records[:maxRecords]
	}
	subs := s.snapshotSubsLocked()
	s.mu.Unlock()
	s.notify(subs)
	return r
}

// Update replaces the stored copy of a record with the same ID.
func (s *Store) Update(r *Record) {
	s.mu.Lock()
	for i, cur := range s.records {
		if cur.ID == r.ID {
			s.records[i] = r
			break
		}
	}
	subs := s.snapshotSubsLocked()
	s.mu.Unlock()
	s.notify(subs)
}

func (s *Store) Get(id int64) *Record {
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, r := range s.records {
		if r.ID == id {
			return r
		}
	}
	return nil
}

func (s *Store) List() []*Record {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]*Record, len(s.records))
	copy(out, s.records)
	return out
}

func (s *Store) snapshotSubsLocked() []chan struct{} {
	out := make([]chan struct{}, 0, len(s.subs))
	for ch := range s.subs {
		out = append(out, ch)
	}
	return out
}

func (s *Store) notify(subs []chan struct{}) {
	for _, ch := range subs {
		select {
		case ch <- struct{}{}:
		default:
		}
	}
}

func (s *Store) Subscribe() chan struct{} {
	ch := make(chan struct{}, 1)
	s.mu.Lock()
	s.subs[ch] = struct{}{}
	s.mu.Unlock()
	return ch
}

func (s *Store) Unsubscribe(ch chan struct{}) {
	s.mu.Lock()
	delete(s.subs, ch)
	s.mu.Unlock()
}
