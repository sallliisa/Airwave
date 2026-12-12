import Foundation

@MainActor
final class PresetActivationCoordinator<Value> {
    private struct Request {
        let key: PresetActivationKey
        let token = ActivationCancellationToken()
        var completions: [(HRIRActivationResult) -> Void]
    }

    private var pending: Request?
    private(set) var currentKey: PresetActivationKey?

    @discardableResult
    func request(
        key: PresetActivationKey,
        build: @escaping (@escaping () -> Bool) throws -> Value,
        onSuccess: @escaping (Value) -> Void,
        onFailure: @escaping (String) -> Void,
        completion: ((HRIRActivationResult) -> Void)? = nil
    ) -> Bool {
        if key == currentKey {
            cancelPending()
            completion?(.success)
            return false
        }
        if key == pending?.key {
            if let completion { pending?.completions.append(completion) }
            return false
        }

        cancelPending()
        let request = Request(key: key, completions: completion.map { [$0] } ?? [])
        pending = request
        let token = request.token
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard !token.isCancelled else { return }
            let result = Result { try build { token.isCancelled } }
            DispatchQueue.main.async {
                guard let self, let active = self.pending, active.token === token else { return }
                self.pending = nil
                let outcome: HRIRActivationResult
                switch result {
                case .success(let value):
                    self.currentKey = key
                    onSuccess(value)
                    outcome = .success
                case .failure(let error):
                    let message = "Failed to activate preset: \(error.localizedDescription)"
                    onFailure(message)
                    outcome = .failure(message)
                }
                active.completions.forEach { $0(outcome) }
            }
        }
        return true
    }

    func deactivate() {
        cancelPending()
        currentKey = nil
    }

    private func cancelPending() {
        pending?.token.cancel()
        pending = nil
    }
}
