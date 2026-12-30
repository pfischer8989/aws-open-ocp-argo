"""Embeddings that need no network and no API key.

The 5gprod app stores its metric rows in a FAISS index and looks rows up by
timestamp text, so lexical hashing finds the right rows. Preprocessing and the
web app both import this class, so both build the same vectors.
"""

from langchain_core.embeddings import Embeddings
from sklearn.feature_extraction.text import HashingVectorizer

_VECTORIZER = HashingVectorizer(n_features=512, alternate_sign=False, norm="l2", token_pattern=r"[A-Za-z0-9_.:-]+")


class LocalEmbeddings(Embeddings):
    def embed_documents(self, texts):
        return _VECTORIZER.transform(texts).toarray().astype("float32").tolist()

    def embed_query(self, text):
        return self.embed_documents([text])[0]
