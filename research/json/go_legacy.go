package main

import "encoding/json"

func selectDecoder(_ string) func([]byte, any) error { return json.Unmarshal }
