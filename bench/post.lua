-- wrk script for POST /json: sends bench/order.json.
local f = assert(io.open("bench/order.json"))
wrk.method = "POST"
wrk.body = f:read("*a")
wrk.headers["Content-Type"] = "application/json"
f:close()
