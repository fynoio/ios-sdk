import Foundation
import UIKit

class JWTRequestHandler {

    func getAndSetJWTToken(
        distinctID: String,
        completionHandler: @escaping @Sendable (Result<Bool, Error>) -> Void
    ) {
        let urlString = "\(FynoConfig.baseURL)/\(Utilities.getWSID())/\(distinctID)/token"
        guard let url = URL(string: urlString) else {
            completionHandler(.failure(NSError(domain: "FynoSDK", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid token URL"])))
            return
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "GET"

        let backgroundTaskID = BackgroundTask.begin()

        let task = RequestHandler.shared.session.dataTask(with: urlRequest) { data, response, error in
            defer { BackgroundTask.end(backgroundTaskID) }

            if let error = error {
                FynoLog.error("JWT request failed: \(error.localizedDescription)", .network)
                completionHandler(.failure(error))
                return
            }

            if let responseData = data,
               let responseBody = String(data: responseData, encoding: .utf8) {
                FynoLog.sensitive("JWT response body:", responseBody, .network)
            }

            guard let httpResponse = response as? HTTPURLResponse else {
                completionHandler(.failure(RequestError.failedWithResponseCode(-1)))
                return
            }

            let statusCode = httpResponse.statusCode
            switch statusCode {
            case 200..<300:
                FynoLog.debug("JWT response code: \(statusCode)", .network)

                guard let responseData = data,
                      let json = try? JSONSerialization.jsonObject(with: responseData, options: []) as? [String: Any],
                      let jwtToken = json["token"] as? String,
                      !jwtToken.isEmpty else {
                    completionHandler(.failure(NSError(
                        domain: "FynoSDK", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Token response did not contain a token"]
                    )))
                    return
                }

                // Saved before reporting success: the caller sends its next request with this token.
                Utilities.setJWTToken(jwtToken: jwtToken)
                completionHandler(.success(true))

            case 400..<500:
                FynoLog.error("JWT request failed with response code: \(statusCode)", .network)
                let message = RequestHandler.serverMessage(from: data) ?? "Token request failed with HTTP status \(statusCode)"
                completionHandler(.failure(NSError(
                    domain: "FynoSDK", code: statusCode,
                    userInfo: [NSLocalizedDescriptionKey: message]
                )))

            default:
                FynoLog.error("JWT request failed with response code: \(statusCode)", .network)
                completionHandler(.failure(RequestError.failedWithResponseCode(statusCode)))
            }
        }

        task.resume()
    }

    enum RequestError: LocalizedError {
        case failedWithResponseCode(Int)

        var errorDescription: String? {
            switch self {
            case .failedWithResponseCode(let code): return "Token request failed with HTTP status \(code)"
            }
        }
    }
}
