import Foundation
import XCTest
@testable import ScribeCore

final class ScribeBatchRequestTests: XCTestCase {
    func testBatchFallbackCarriesTheLiveNoVerbatimSetting() throws {
        for noVerbatim in [false, true] {
            let request = ScribeBatchRequest.build(
                audio: Data([1, 2, 3]), fileName: "test.wav", apiKey: "test-key",
                model: ScribeModels.batchV3, language: "ru",
                keyterms: ["An ElevenLabs phrase", "invalid[term]"], noVerbatim: noVerbatim,
                timeout: 30, boundary: "test-boundary"
            )
            let body = try XCTUnwrap(request.httpBody)
            let text = try XCTUnwrap(String(data: body, encoding: .utf8))
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url, ScribeBatchRequest.endpoint)
            XCTAssertEqual(request.value(forHTTPHeaderField: "xi-api-key"), "test-key")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "multipart/form-data; boundary=test-boundary")
            XCTAssertTrue(text.contains("name=\"no_verbatim\"\r\n\r\n\(noVerbatim)\r\n"))
            XCTAssertEqual(text.components(separatedBy: "name=\"no_verbatim\"").count, 2)
            XCTAssertTrue(text.contains("name=\"model_id\"\r\n\r\nscribe_v3\r\n"))
            XCTAssertTrue(text.contains("name=\"language_code\"\r\n\r\nru\r\n"))
            XCTAssertTrue(text.contains("name=\"keyterms\"\r\n\r\nAn ElevenLabs phrase\r\n"))
            XCTAssertFalse(text.contains("invalid[term]"))
            XCTAssertNotNil(body.range(of: Data([1, 2, 3])))
        }
    }

    func testBatchAutoLanguageOmitsLanguageCode() throws {
        let request = ScribeBatchRequest.build(
            audio: Data(), fileName: "test.wav", apiKey: "test-key", model: ScribeModels.batchV2, language: "auto",
            keyterms: [], noVerbatim: false, timeout: 15
        )
        let text = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        XCTAssertFalse(text.contains("language_code"))
        XCTAssertEqual(request.timeoutInterval, 15)
    }

    func testStubbedTransportSendsConfiguredNoVerbatimAndKeepsBatchModel() async throws {
        actor RequestRecorder {
            var lastRequest: URLRequest?
            func record(_ request: URLRequest) { lastRequest = request }
        }

        for (noVerbatim, model) in [(false, ScribeModels.batchV3), (true, ScribeModels.batchV2)] {
            let recorder = RequestRecorder()
            let transcript = try await ScribeBatchRequest.transcribe(
                audio: Data([9, 8, 7]), fileName: "clip.wav", apiKey: "stub-key",
                model: model, language: "auto",
                keyterms: ["Valid term", "one two three four five six", "bad<term>"],
                noVerbatim: noVerbatim, timeout: 20, boundary: "stub-boundary"
            ) { request in
                await recorder.record(request)
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil
                )!
                return (Data(#"{"text":"verbatim output"}"#.utf8), response)
            }

            XCTAssertEqual(transcript, "verbatim output")
            let recorded = await recorder.lastRequest
            let sent = try XCTUnwrap(recorded)
            let body = String(decoding: try XCTUnwrap(sent.httpBody), as: UTF8.self)
            XCTAssertEqual(sent.httpMethod, "POST")
            XCTAssertEqual(sent.url, ScribeBatchRequest.endpoint)
            XCTAssertEqual(sent.value(forHTTPHeaderField: "xi-api-key"), "stub-key")
            XCTAssertTrue(body.contains("name=\"no_verbatim\"\r\n\r\n\(noVerbatim)\r\n"))
            XCTAssertTrue(body.contains("name=\"model_id\"\r\n\r\n\(model)\r\n"))
            XCTAssertTrue(body.contains("name=\"keyterms\"\r\n\r\nValid term\r\n"))
            XCTAssertFalse(body.contains("one two three four five six"))
            XCTAssertFalse(body.contains("bad<term>"))
            XCTAssertFalse(body.contains("language_code"))
        }
    }

    func testStubbedTransportSurfacesHTTPErrors() async throws {
        do {
            _ = try await ScribeBatchRequest.transcribe(
                audio: Data([1]), fileName: "clip.wav", apiKey: "stub-key",
                model: ScribeModels.batchV3, language: nil, keyterms: [],
                noVerbatim: false, timeout: 10
            ) { request in
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: nil
                )!
                return (Data(), response)
            }
            XCTFail("Expected HTTP status error")
        } catch let ScribeBatchRequest.RequestError.httpStatus(code, _) {
            XCTAssertEqual(code, 429)
        }
    }
}
