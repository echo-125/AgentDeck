package main

import (
	"fmt"
	"testing"
)

func TestStoreKeepsNewest20(t *testing.T) {
	s := NewStore()
	for i := 0; i < 25; i++ {
		s.Add(&Record{Text: fmt.Sprintf("r%d", i)})
	}
	list := s.List()
	if len(list) != maxRecords {
		t.Fatalf("len = %d, want %d", len(list), maxRecords)
	}
	if list[0].Text != "r24" {
		t.Fatalf("newest = %q, want r24", list[0].Text)
	}
	if list[len(list)-1].Text != "r5" {
		t.Fatalf("oldest kept = %q, want r5", list[len(list)-1].Text)
	}
}

func TestStoreIDsAreUnique(t *testing.T) {
	s := NewStore()
	a := s.Add(&Record{Text: "a"})
	b := s.Add(&Record{Text: "b"})
	if a.ID == b.ID || a.ID == 0 {
		t.Fatalf("ids not unique: %d %d", a.ID, b.ID)
	}
	if got := s.Get(b.ID); got == nil || got.Text != "b" {
		t.Fatal("Get failed")
	}
}

func TestStoreSubscribeNotifies(t *testing.T) {
	s := NewStore()
	ch := s.Subscribe()
	defer s.Unsubscribe(ch)
	s.Add(&Record{Text: "x"})
	select {
	case <-ch:
	default:
		t.Fatal("subscriber was not notified")
	}
}
