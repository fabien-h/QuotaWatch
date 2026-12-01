import Foundation
import Testing
@testable import QuotaWatch

@Suite("Quota Parsing & Formatting")
struct QuotaParsingTests {
    @Test("Parses Claude Code OAuth usage response")
    func parseClaudeUsage() throws {
        let json = """
        {
          "five_hour": {
            "utilization": 22.5,
            "resets_at": "2026-12-01T21:00:00Z"
          },
          "seven_day": {
            "utilization": 34.0,
            "resets_at": "2026-12-05T08:00:00Z"
          },
          "seven_day_sonnet": {
            "utilization": 12.0,
            "resets_at": "2026-12-05T08:00:00Z"
          }
        }
        """
        let snap = try ClaudeQuotaFetcher.parse(data: Data(json.utf8), planName: "Max 5x")
        #expect(snap.provider == .claude)
        #expect(snap.planName == "Max 5x")
        #expect(snap.weeklyWindow?.remainingInt == 66)
        #expect(snap.shortTermWindow?.remainingInt == 78)
        #expect(snap.extraWindows.count == 1)
        #expect(snap.extraWindows.first?.remainingInt == 88)
        #expect(snap.weeklyWindow?.resetsAt != nil)
    }

    @Test("Parses Codex wham/usage response")
    func parseCodexUsage() throws {
        let now = Date(timeIntervalSince1970: 1_796_140_800)
        let json = """
        {
          "plan_type": "plus",
          "rate_limit": {
            "allowed": true,
            "limit_reached": false,
            "primary_window": {
              "used_percent": 15.0,
              "limit_window_seconds": 18000,
              "reset_after_seconds": 7200
            },
            "secondary_window": {
              "used_percent": 41.2,
              "limit_window_seconds": 604800,
              "reset_at": 1796486400
            }
          }
        }
        """
        let snap = try CodexQuotaFetcher.parse(data: Data(json.utf8), now: now)
        #expect(snap.provider == .codex)
        #expect(snap.planName == "Plus")
        #expect(snap.weeklyWindow?.remainingInt == 59)
        #expect(snap.shortTermWindow?.remainingInt == 85)
        #expect(snap.weeklyWindow?.resetsAt == Date(timeIntervalSince1970: 1_796_486_400))
    }

    @Test("Parses Antigravity GetUserStatus and deduplicates shared pools")
    func parseAntigravityStatus() throws {
        let now = ISO8601DateFormatter().date(from: "2026-12-01T16:00:00Z")!
        let json = """
        {
          "userStatus": {
            "planStatus": {
              "planInfo": {
                "planDisplayName": "Google AI Pro"
              }
            },
            "cascadeModelConfigData": {
              "clientModelConfigs": [
                {
                  "label": "Gemini 3 Pro (High)",
                  "quotaInfo": {
                    "remainingFraction": 0.72,
                    "resetTime": "2026-12-04T16:00:00Z"
                  }
                },
                {
                  "label": "Gemini 3 Pro (Low)",
                  "quotaInfo": {
                    "remainingFraction": 0.72,
                    "resetTime": "2026-12-04T16:00:00Z"
                  }
                },
                {
                  "label": "Claude Sonnet 4.5",
                  "quotaInfo": {
                    "remainingFraction": 0.40,
                    "resetTime": "2026-12-01T20:30:00Z"
                  }
                }
              ]
            }
          }
        }
        """
        let snap = try AntigravityQuotaFetcher.parse(data: Data(json.utf8), now: now)
        #expect(snap.provider == .antigravity)
        #expect(snap.planName == "Google AI Pro")
        #expect(snap.weeklyWindow?.remainingInt == 72)
        #expect(snap.shortTermWindow?.remainingInt == 40)
        #expect(snap.extraWindows.isEmpty)
    }

    @Test("Parses Antigravity RetrieveUserQuotaSummary weekly and 5-hour buckets")
    func parseAntigravityQuotaSummary() throws {
        let now = ISO8601DateFormatter().date(from: "2026-12-01T21:37:00Z")!
        let json = """
        {
          "response": {
            "groups": [
              {
                "displayName": "Gemini Models",
                "buckets": [
                  {
                    "bucketId": "gemini-weekly",
                    "displayName": "Weekly Limit Remaining",
                    "window": "weekly",
                    "remainingFraction": 0.84,
                    "resetTime": "2026-12-08T15:39:17Z"
                  },
                  {
                    "bucketId": "gemini-5h",
                    "displayName": "Five Hour Limit Remaining",
                    "window": "5h",
                    "remainingFraction": 0.99,
                    "resetTime": "2026-12-02T01:39:17Z"
                  }
                ]
              },
              {
                "displayName": "Claude and GPT models",
                "buckets": [
                  {
                    "bucketId": "3p-weekly",
                    "displayName": "Weekly Limit Remaining",
                    "window": "weekly",
                    "remainingFraction": 0.75
                  }
                ]
              }
            ]
          }
        }
        """
        let snap = try AntigravityQuotaFetcher.parseQuotaSummary(data: Data(json.utf8), planName: "Pro", now: now)
        #expect(snap.provider == .antigravity)
        #expect(snap.planName == "Pro")
        #expect(snap.weeklyWindow?.label == "Weekly (Gemini)")
        #expect(snap.weeklyWindow?.remainingInt == 84)
        #expect(snap.shortTermWindow?.label == "5-hour (Gemini)")
        #expect(snap.shortTermWindow?.remainingInt == 99)
        #expect(snap.extraWindows.count == 1)
        #expect(snap.extraWindows.first?.label == "Weekly (Claude / GPT)")
        #expect(snap.extraWindows.first?.remainingInt == 75)
    }

    @Test("Formats human-readable reset countdowns")
    func formatCountdowns() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(DurationFormatter.countdown(until: now.addingTimeInterval(3 * 86_400 + 14 * 3_600), from: now) == "3d 14h")
        #expect(DurationFormatter.countdown(until: now.addingTimeInterval(4 * 3_600 + 22 * 60), from: now) == "4h 22m")
        #expect(DurationFormatter.countdown(until: now.addingTimeInterval(18 * 60), from: now) == "18m")
        #expect(DurationFormatter.countdown(until: now.addingTimeInterval(-10), from: now) == "Resetting…")
    }
}
