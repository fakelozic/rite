package main

import v2 "encoding/json/v2"

func selectDecoder(_ string) func([]byte, any) error {
	return func(data []byte, out any) error { return v2.Unmarshal(data, out) }
}
