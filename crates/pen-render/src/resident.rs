/// Mirror of a GPU buffer with a single writer. Upload the smallest contiguous
/// patch, keeping a stable prefix and suffix (including inactive view planes).
/// Buffer growth discards all previous words. Shrinking a logical table does
/// not shrink its allocation, so its unused tail is still valid on the GPU.
#[derive(Default)]
pub(crate) struct ResidentWords(Vec<u32>);

impl ResidentWords {
    fn patch(&mut self, words: &[u32], replaced: bool) -> std::ops::Range<usize> {
        if replaced {
            self.0.clear();
        }
        let common = words.len().min(self.0.len());
        let start = if self.0[..common] == words[..common] {
            common
        } else {
            (0..common).find(|&i| self.0[i] != words[i]).unwrap()
        };
        let mut end = words.len();
        if common == end {
            while end > start && self.0[end - 1] == words[end - 1] {
                end -= 1;
            }
        } else {
            self.0.resize(end, 0);
        }
        self.0[start..end].copy_from_slice(&words[start..end]);
        start..end
    }

    pub(crate) fn upload(&mut self, queue: &wgpu::Queue, buffer: &wgpu::Buffer, words: &[u32], replaced: bool) -> u64 {
        self.upload_at(queue, buffer, 0, words, replaced)
    }

    pub(crate) fn upload_at(
        &mut self,
        queue: &wgpu::Queue,
        buffer: &wgpu::Buffer,
        base_offset: u64,
        words: &[u32],
        replaced: bool,
    ) -> u64 {
        let patch = self.patch(words, replaced);
        if !patch.is_empty() {
            queue.write_buffer(
                buffer,
                base_offset + patch.start as u64 * 4,
                bytemuck::cast_slice(&words[patch.clone()]),
            );
        }
        patch.len() as u64 * 4
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn resident_words_survive_shorter_views_changes_and_reallocation() {
        let mut cache = ResidentWords::default();
        let mut gpu = [u32::MAX; 8];
        for (words, replaced, range) in [
            (&[0, 3, 5, 0][..], true, 0..4),
            (&[0, 3], false, 2..2),
            (&[0, 7, 5, 0], false, 1..2),
            (&[0, 7, 5, 0], false, 4..4),
            (&[0, 7, 5, 0, 1], false, 4..5),
            (&[0, 7, 5, 0, 1, 0], true, 0..6),
        ] {
            if replaced {
                gpu.fill(u32::MAX);
            }
            let patch = cache.patch(words, replaced);
            assert_eq!(patch, range);
            gpu[patch.clone()].copy_from_slice(&words[patch]);
            assert_eq!(&gpu[..words.len()], words);
        }
    }
}
