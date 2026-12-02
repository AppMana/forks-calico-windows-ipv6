// Copyright (c) 2026 AppMana. All rights reserved.

package wfp

import (
	"encoding/xml"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/projectcalico/calico/goldmane/proto"
)

type Direction int

const (
	DirectionUnknown Direction = iota
	DirectionInbound
	DirectionOutbound
)

type WFPEvent struct {
	EventID     int
	Timestamp   time.Time
	Direction   Direction
	SourceIP    string
	SourcePort  int64
	DestIP      string
	DestPort    int64
	Protocol    string
	Application string
	FilterRTID  string
}

func (e WFPEvent) Action() proto.Action {
	if e.EventID == 5157 {
		return proto.Action_Deny
	}
	return proto.Action_Allow
}

func (e WFPEvent) Reporter() proto.Reporter {
	if e.Direction == DirectionInbound {
		return proto.Reporter_Dst
	}
	return proto.Reporter_Src
}

type xmlEvent struct {
	System struct {
		EventID     int `xml:"EventID"`
		TimeCreated struct {
			SystemTime string `xml:"SystemTime,attr"`
		} `xml:"TimeCreated"`
	} `xml:"System"`
	EventData struct {
		Data []struct {
			Name  string `xml:"Name,attr"`
			Value string `xml:",chardata"`
		} `xml:"Data"`
	} `xml:"EventData"`
}

func protocolName(raw string) string {
	switch strings.TrimSpace(raw) {
	case "6":
		return "TCP"
	case "17":
		return "UDP"
	case "1":
		return "ICMP"
	case "58":
		return "ICMPv6"
	default:
		return strings.TrimSpace(raw)
	}
}

func parseDirection(raw string) Direction {
	switch strings.TrimSpace(raw) {
	case "%%14592", "Inbound":
		return DirectionInbound
	case "%%14593", "Outbound":
		return DirectionOutbound
	default:
		return DirectionUnknown
	}
}

// ParseEventXML parses a Windows Filtering Platform Security Event Log XML record
// (Event ID 5156 Allow or 5157 Block) into a normalized WFPEvent.
func ParseEventXML(raw []byte) (WFPEvent, error) {
	var doc xmlEvent
	if err := xml.Unmarshal(raw, &doc); err != nil {
		return WFPEvent{}, fmt.Errorf("unmarshal WFP XML: %w", err)
	}
	if doc.System.EventID != 5156 && doc.System.EventID != 5157 {
		return WFPEvent{}, fmt.Errorf("unsupported WFP EventID %d (expected 5156 or 5157)", doc.System.EventID)
	}
	ts, err := time.Parse(time.RFC3339Nano, doc.System.TimeCreated.SystemTime)
	if err != nil {
		ts = time.Now().UTC()
	}
	ev := WFPEvent{
		EventID:   doc.System.EventID,
		Timestamp: ts,
	}
	for _, d := range doc.EventData.Data {
		v := strings.TrimSpace(d.Value)
		switch d.Name {
		case "Application":
			ev.Application = v
		case "Direction":
			ev.Direction = parseDirection(v)
		case "SourceAddress":
			ev.SourceIP = v
		case "SourcePort":
			if p, err := strconv.ParseInt(v, 10, 64); err == nil {
				ev.SourcePort = p
			}
		case "DestAddress":
			ev.DestIP = v
		case "DestPort":
			if p, err := strconv.ParseInt(v, 10, 64); err == nil {
				ev.DestPort = p
			}
		case "Protocol":
			ev.Protocol = protocolName(v)
		case "FilterRTID":
			ev.FilterRTID = v
		}
	}
	if ev.SourceIP == "" || ev.DestIP == "" {
		return WFPEvent{}, fmt.Errorf("WFP event missing SourceAddress or DestAddress")
	}
	return ev, nil
}
