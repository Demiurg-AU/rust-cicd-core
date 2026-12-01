// Minimal reproduction distilled from objc2 0.4.1 (src/declare/ivar.rs and
// src/declare/ivar_forwarding_impls.rs). No dependencies.
use std::marker::PhantomData;
use std::ops::Deref;

pub trait InnerIvarType {
    type Output;
}

pub trait IvarType {
    type Type: InnerIvarType;
}

pub struct Ivar<I: IvarType> {
    item: PhantomData<I>,
}

impl<I: IvarType> Deref for Ivar<I> {
    type Target = <I::Type as InnerIvarType>::Output;
    fn deref(&self) -> &Self::Target {
        unimplemented!()
    }
}

impl<I: IvarType> std::ops::DerefMut for Ivar<I> {
    fn deref_mut(&mut self) -> &mut Self::Target {
        unimplemented!()
    }
}

impl<I: IvarType> Iterator for Ivar<I>
where
    <Self as Deref>::Target: Iterator,
{
    type Item = <<Self as Deref>::Target as Iterator>::Item;
    fn next(&mut self) -> Option<<<Self as Deref>::Target as Iterator>::Item> {
        (**self).next()
    }
    fn nth(&mut self, n: usize) -> Option<<<Self as Deref>::Target as Iterator>::Item> {
        (**self).nth(n)
    }
}

impl<I: IvarType> DoubleEndedIterator for Ivar<I>
where
    <Self as Deref>::Target: DoubleEndedIterator,
{
    fn next_back(&mut self) -> Option<<<Self as Deref>::Target as Iterator>::Item> {
        (**self).next_back()
    }
    fn nth_back(&mut self, n: usize) -> Option<<<Self as Deref>::Target as Iterator>::Item> {
        (**self).nth_back(n)
    }
}
