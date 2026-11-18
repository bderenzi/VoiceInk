import Foundation

class OpenAICompatibleTranscriptionService {
    func transcribe(
        audioURL: URL, model: CustomCloudModel, context: TranscriptionRequestContext, timeout: TimeInterval
    ) async throws -> String {
        guard let audioData = try? Data(contentsOf: audioURL) else {
            throw CloudTranscriptionError.audioFileNotFound
        }

        let data = try await send(
            audioData: audioData,
            fileName: audioURL.lastPathComponent,
            model: model,
            language: context.language,
            responseFormat: "json",
            timestampGranularities: [],
            timeout: timeout
        )

        do {
            return try JSONDecoder().decode(TranscriptionResponse.self, from: data).text
        } catch {
            throw CloudTranscriptionError.noTranscriptionReturned
        }
    }

    /// Transcribes a short in-memory WAV window for the live preview.
    /// When `includeWordTimestamps` is set, asks for `verbose_json` with word timings.
    func transcribePreviewWindow(
        wavData: Data, model: CustomCloudModel, language: String?, includeWordTimestamps: Bool,
        timeout: TimeInterval
    ) async throws -> PreviewWindowResponse {
        let data = try await send(
            audioData: wavData,
            fileName: "preview.wav",
            model: model,
            language: language,
            responseFormat: includeWordTimestamps ? "verbose_json" : "json",
            timestampGranularities: includeWordTimestamps ? ["word"] : [],
            timeout: timeout
        )

        do {
            return try JSONDecoder().decode(PreviewWindowResponse.self, from: data)
        } catch {
            throw CloudTranscriptionError.noTranscriptionReturned
        }
    }

    private func send(
        audioData: Data, fileName: String, model: CustomCloudModel, language: String?, responseFormat: String,
        timestampGranularities: [String], timeout: TimeInterval
    ) async throws -> Data {
        guard let url = URL(string: model.apiEndpoint) else {
            throw NSError(
                domain: "CustomWhisperTranscriptionService", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid API endpoint URL"])
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(model.apiKey)", forHTTPHeaderField: "Authorization")

        let body = buildRequestBody(
            audioData: audioData, fileName: fileName, modelName: model.modelName, boundary: boundary,
            language: language, responseFormat: responseFormat, timestampGranularities: timestampGranularities)
        // Ephemeral session per request: the shared session persists Alt-Svc and upgrades
        // new connections to HTTP/3, but QUIC bulk uploads blackhole behind VPNs that drop
        // full-size UDP datagrams (e.g. GlobalProtect), timing out large audio uploads.
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.upload(for: request, from: body)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw CloudTranscriptionError.networkError(URLError(.badServerResponse))
        }

        if !(200...299).contains(httpResponse.statusCode) {
            let errorMessage = String(data: data, encoding: .utf8) ?? "No error message"
            throw CloudTranscriptionError.apiRequestFailed(statusCode: httpResponse.statusCode, message: errorMessage)
        }

        return data
    }

    private func buildRequestBody(
        audioData: Data, fileName: String, modelName: String, boundary: String, language: String?,
        responseFormat: String, timestampGranularities: [String]
    ) -> Data {
        let selectedLanguage = language ?? "auto"
        let crlf = "\r\n"
        var body = Data()

        func append(_ string: String) { body.append(string.data(using: .utf8)!) }
        func field(_ name: String, _ value: String) {
            append("--\(boundary)\(crlf)")
            append("Content-Disposition: form-data; name=\"\(name)\"\(crlf)\(crlf)")
            body.append(value.data(using: .utf8)!)
            append(crlf)
        }

        append("--\(boundary)\(crlf)")
        append("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\(crlf)")
        append("Content-Type: audio/wav\(crlf)\(crlf)")
        body.append(audioData)
        append(crlf)

        field("model", modelName)
        field("response_format", responseFormat)
        field("temperature", "0")

        for granularity in timestampGranularities {
            field("timestamp_granularities[]", granularity)
        }

        if selectedLanguage != "auto" && !selectedLanguage.isEmpty {
            field("language", selectedLanguage)
        }

        append("--\(boundary)--\(crlf)")
        return body
    }

    private struct TranscriptionResponse: Decodable {
        let text: String
        let language: String?
        let duration: Double?
    }

    /// `json` or `verbose_json` response. `words` is present only when the server honours
    /// `timestamp_granularities[]=word`; times are relative to the start of the uploaded audio.
    struct PreviewWindowResponse: Decodable {
        struct Word: Decodable {
            let word: String
            let start: Double
            let end: Double
        }

        let text: String
        let words: [Word]?
    }
}
