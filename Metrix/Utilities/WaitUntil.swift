import Observation

/// Returns once `condition` holds, or the task is cancelled. Wakes only when
/// something observable it reads has changed.
@MainActor
func waits(until condition: @escaping @MainActor () -> Bool) async {
    for await holds in Observations(condition) where holds { return }
}
