package esp

import (
	"encoding/json"
	"fmt"
	"net"
	"time"

	"github.com/s4bb4t/ambi/internal/converter"
)

type Zone struct {
	Number  uint16 `json:"zone"`
	Surface uint16 `json:"surface"`
	X       uint16 `json:"x"`
	Y       uint16 `json:"y"`
	Width   uint16 `json:"w"`
	Height  uint16 `json:"h"`
}

type Layout struct {
	Revision uint32 `json:"revision"`
	Zones    []Zone `json:"zones"`
}

type layoutPage struct {
	Layout
	Version   int    `json:"v"`
	Type      string `json:"type"`
	RequestID uint32 `json:"requestId"`
	Offset    int    `json:"offset"`
	Total     int    `json:"total"`
}

// FetchLayout retrieves all pages from the connected ESP, preserving its zone order.
func FetchLayout(target string) (Layout, error) {
	conn, err := net.DialTimeout("udp", target, time.Second)
	if err != nil {
		return Layout{}, fmt.Errorf("connect to ESP: %w", err)
	}
	defer func() { _ = conn.Close() }()

	deadline := time.Now().Add(5 * time.Second)
	var requestID uint32
	for range 3 {
		layout, err := fetchPages(conn, deadline, &requestID)
		if err != nil {
			return Layout{}, err
		}
		if layout.Zones != nil {
			return layout, nil
		}
	}
	return Layout{}, fmt.Errorf("ESP layout changed while fetching pages")
}

// fetchPages returns an empty result if the revision changes mid-fetch.
func fetchPages(conn net.Conn, deadline time.Time, requestID *uint32) (Layout, error) {
	layout := Layout{Zones: []Zone{}}
	seen := make(map[uint16]bool)
	var total int
	for offset := 0; ; offset = len(layout.Zones) {
		*requestID += 1
		page, err := fetchPage(conn, deadline, *requestID, offset)
		if err != nil {
			return Layout{}, err
		}
		if offset == 0 {
			layout.Revision, total = page.Revision, page.Total
		} else if page.Revision != layout.Revision || page.Total != total {
			return Layout{}, nil
		}
		if total < 0 || total > 65535 || len(page.Zones) > 8 ||
			offset+len(page.Zones) > total || (offset < total && len(page.Zones) == 0) {
			return Layout{}, fmt.Errorf("invalid ESP layout page at offset %d", offset)
		}
		for _, zone := range page.Zones {
			if seen[zone.Number] || zone.Width == 0 || zone.Height == 0 ||
				int(zone.X)+int(zone.Width) > 10000 || int(zone.Y)+int(zone.Height) > 10000 {
				return Layout{}, fmt.Errorf("invalid or duplicate ESP zone %d", zone.Number)
			}
			seen[zone.Number] = true
			layout.Zones = append(layout.Zones, zone)
		}
		if len(layout.Zones) == total {
			return layout, nil
		}
	}
}

// fetchPage retries the same request after a timeout and skips unrelated replies.
func fetchPage(conn net.Conn, deadline time.Time, requestID uint32, offset int) (layoutPage, error) {
	request := fmt.Appendf(nil, `{"v":1,"type":"layout.get","requestId":%d,"offset":%d}`, requestID, offset)
	var buf [1201]byte
	for range 3 {
		if err := conn.SetDeadline(time.Now().Add(500 * time.Millisecond)); err != nil {
			return layoutPage{}, err
		}
		if time.Now().After(deadline) {
			break
		}
		if _, err := conn.Write(request); err != nil {
			return layoutPage{}, fmt.Errorf("request ESP layout: %w", err)
		}
		for {
			n, err := conn.Read(buf[:])
			if err != nil {
				if failure, ok := err.(net.Error); ok && failure.Timeout() {
					break
				}
				return layoutPage{}, fmt.Errorf("read ESP layout: %w", err)
			}
			var page layoutPage
			if n <= 1200 && json.Unmarshal(buf[:n], &page) == nil &&
				page.Version == 1 && page.Type == "layout" && page.RequestID == requestID &&
				page.Offset == offset && page.Zones != nil {
				return page, nil
			}
		}
	}
	return layoutPage{}, fmt.Errorf("ESP did not answer layout request at offset %d", offset)
}

// SendColor sends one v1 zone update.
func SendColor(conn net.Conn, revision uint32, zone uint32, rgb converter.RGB) error {
	packet := fmt.Appendf(nil, `{"v":1,"type":"zone.color","revision":%d,"zone":%d,"r":%d,"g":%d,"b":%d}`,
		revision, zone, rgb.R, rgb.G, rgb.B)
	_, err := conn.Write(packet)
	return err
}
