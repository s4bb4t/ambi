package main

import (
	"bufio"
	"encoding/binary"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"os"
	"time"

	"github.com/s4bb4t/ambi/internal/converter"
	"github.com/s4bb4t/ambi/internal/esp"
	"github.com/s4bb4t/ambi/internal/pipe"
)

type result struct {
	DisplayID uint32 `json:"displayID"`
	RegionID  uint32 `json:"regionID"`
	converter.RGB
}

// main wires the Swift pipes, converter, and optional UDP destination.
func main() {
	target := flag.String("target", "", "ESP UDP address")
	discover := flag.Bool("discover", false, "Find local ESP receivers")
	fetchLayout := flag.Bool("layout", false, "Fetch the ESP layout and print JSON")
	revision := flag.Uint("revision", 0, "ESP layout revision")
	flag.Parse()

	var err error
	if *discover {
		var receivers []string
		receivers, err = esp.Discover()
		if err == nil {
			err = json.NewEncoder(os.Stdout).Encode(receivers)
		}
	} else if *fetchLayout {
		var layout esp.Layout
		layout, err = esp.FetchLayout(*target)
		if err == nil {
			err = json.NewEncoder(os.Stdout).Encode(layout)
		}
	} else {
		err = run(os.Stdin, os.Stdout, *target, uint32(*revision), converter.Processor{})
	}
	if err != nil {
		slog.Error("Ambi worker stopped", "error", err)
		os.Exit(1)
	}
}

// run owns the UDP socket and processes input until Swift closes stdin.
func run(input io.Reader, preview io.Writer, target string, revision uint32, processor converter.Converter) error {
	var output net.Conn
	if target != "" {
		var err error
		output, err = net.Dial("udp", target)
		if err != nil {
			return fmt.Errorf("open UDP destination: %w", err)
		}
		defer func() { _ = output.Close() }()
	}

	reader := bufio.NewReader(input)
	type zoneState struct {
		color converter.RGB
		sent  time.Time
	}
	colors := make(map[uint32]zoneState)
	var payload []byte
	power, brightness := true, uint8(100)
	send := func(zone uint32, color converter.RGB) {
		if output == nil {
			return
		}
		if !power {
			color = converter.RGB{}
		}
		color.R = uint8((uint16(color.R)*uint16(brightness) + 50) / 100)
		color.G = uint8((uint16(color.G)*uint16(brightness) + 50) / 100)
		color.B = uint8((uint16(color.B)*uint16(brightness) + 50) / 100)
		if err := esp.SendColor(output, revision, zone, color); err != nil {
			slog.Warn("could not send color over UDP", "error", err)
		}
	}
	defer func() {
		power = false
		for zone, state := range colors {
			send(zone, state.color)
		}
	}()

	for {
		magic, err := reader.Peek(4)
		if err == io.EOF && len(magic) == 0 {
			return nil
		}
		if err != nil {
			return fmt.Errorf("read message prefix: %w", err)
		}
		if string(magic) == "AMBC" {
			var control [6]byte
			if _, err := io.ReadFull(reader, control[:]); err != nil {
				return fmt.Errorf("read lighting controls: %w", err)
			}
			if control[4] > 1 || control[5] > 100 {
				return fmt.Errorf("invalid lighting controls")
			}
			power, brightness = control[4] == 1, control[5]
			for zone, state := range colors {
				send(zone, state.color)
			}
			continue
		}

		if string(magic) == "AMBR" {
			var header [6]byte
			if _, err := io.ReadFull(reader, header[:]); err != nil {
				return fmt.Errorf("read color batch header: %w", err)
			}
			const entrySize = 5
			size := int(binary.LittleEndian.Uint16(header[4:])) * entrySize
			if cap(payload) < size {
				payload = make([]byte, size)
			}
			payload = payload[:size]
			if _, err := io.ReadFull(reader, payload); err != nil {
				return fmt.Errorf("read color batch: %w", err)
			}
			now := time.Now()
			for i := 0; i < len(payload); i += entrySize {
				entry := payload[i : i+entrySize]
				zone := uint32(binary.LittleEndian.Uint16(entry))
				color := converter.RGB{R: entry[2], G: entry[3], B: entry[4]}
				if previous := colors[zone]; color != previous.color || now.Sub(previous.sent) >= time.Second {
					colors[zone] = zoneState{color: color, sent: now}
					if power || previous.sent.IsZero() {
						send(zone, color)
					}
				}
			}
			continue
		}

		frame, err := pipe.ReadFrame(reader)
		if err != nil {
			return fmt.Errorf("read frame: %w", err)
		}

		color, err := processor.Convert(frame)
		if err != nil {
			slog.Warn("could not convert frame", "error", err)
			continue
		}

		packet, err := json.Marshal(result{DisplayID: frame.DisplayID, RegionID: frame.RegionID, RGB: color})
		if err != nil {
			return fmt.Errorf("encode color result: %w", err)
		}
		if _, err := preview.Write(append(packet, '\n')); err != nil {
			return fmt.Errorf("write color preview: %w", err)
		}
		colors[frame.RegionID] = zoneState{color: color, sent: time.Now()}
		if power {
			send(frame.RegionID, color)
		} else if output != nil {
			// A region may produce its first frame while lighting is disabled.
			send(frame.RegionID, converter.RGB{})
		}
	}
}
