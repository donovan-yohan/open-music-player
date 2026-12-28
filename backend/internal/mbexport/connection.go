package mbexport

import "net/url"

// ReplicaURL pins the mirror and configures its connection as read-only.
func ReplicaURL(raw string) (string, bool) {
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "postgres" && u.Scheme != "postgresql") || u.Hostname() == "" || u.Port() == "" || u.User.Username() == "" || len(u.Path) < 2 || u.Fragment != "" {
		return "", false
	}
	q, err := url.ParseQuery(u.RawQuery)
	if err != nil {
		return "", false
	}
	for key, values := range q {
		if len(values) != 1 {
			return "", false
		}
		switch key {
		case "sslmode", "sslcert", "sslkey", "sslrootcert", "role":
		default:
			return "", false
		}
	}
	if !q.Has("sslmode") {
		q.Set("sslmode", "verify-full")
	}
	q.Set("connect_timeout", "10")
	q.Set("default_transaction_read_only", "on")
	u.RawQuery = q.Encode()
	return u.String(), true
}
